import RoostDomain
import RoostIdentity
import SwiftUI

struct ListMembershipPresentation { let open: (UserRowModel) -> Void }
struct ListMembershipRequest: Identifiable {
  let id = UUID()
  let owner: AccountRef
  let user: UserRowModel
}

#if os(iOS)
  /// Add/remove from Lists for one profile: the account's own lists, each marked with whether the
  /// user is on it. Saved marks show and act at once while a fresh read runs; each change moves
  /// its mark immediately and returns it if X refuses the member write.
  struct ListMembershipSheet: View {
    let user: UserRowModel
    let owner: AccountRef
    let reading: ReadingServices
    let collections: CollectionServices
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.readingServices.preferences) private var preferences
    @State private var model = TimelinePageModel()
    @State private var openedAt = ContinuousClock.now
    @State private var creating = false

    private nonisolated struct TaskKey: Hashable, Sendable {
      let query: QueryIdentity
      let owner: AccountRef
    }
    private var query: QueryIdentity {
      QueryIdentity(
        account: owner.id, timeline: .userLists, owner: user.id.userID, child: "ownerships")
    }
    private var manager: ListManagementModel { collections.listManagement }
    /// The marks shown were read after the sheet opened.
    private var fresh: Bool {
      guard let receipt = model.state?.lastRefresh else { return false }
      return receipt.startedAt >= openedAt
    }
    private var loading: Bool {
      model.phase == .opening || model.state?.loads[.refresh].isLoading == true
    }

    var body: some View {
      let lists =
        model.owns(query: query, account: owner)
        ? ListPeopleProjection.visibleLists(
          rows: model.rows, owner: owner, managerOwner: manager.owner,
          deleted: manager.deleted, summaries: manager.summaries)
        : []
      NavigationStack {
        ReadingList {
          Section {
            // A grouped sheet says what its group holds inside the group, as settings pages do.
            if loading, lists.isEmpty {
              InlineState()
            } else if lists.isEmpty, fresh, !refreshFailed {
              InlineState(empty: Text("No lists yet"))
            }
            ForEach(lists, id: \.id) { list in row(list) }
            if refreshFailed {
              InlineState(
                failure: Text("Lists could not be read"), retry: RetryAction { model.reload() })
            }
          } footer: {
            if let username = user.username {
              Text("Choose the lists @\(username) is on. Each change is saved right away.")
            }
          }
          ListManagementNotice(manager: manager)
        }
        .accessibilityIdentifier("list-membership-sheet")
        .navigationTitle("Add or remove from lists")
        #if canImport(UIKit)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
          // Creating sits beside Done; the leading place is for leaving a sheet.
          if manager.available {
            ToolbarItem(placement: .primaryAction) {
              Button("Create list", systemImage: "plus") { creating = true }
                .disabled(
                  manager.isBusy(ListManagementModel.creationKey) || manager.cooldown.waiting
                )
                .accessibilityIdentifier("list-membership-create")
            }
          }
          ToolbarItem(placement: .confirmationAction) {
            ModalDoneButton { dismiss() }.accessibilityIdentifier("list-membership-done")
          }
        }
        .refreshable { await model.refresh() }
        .sheet(isPresented: $creating) {
          ListEditorView(owner: owner, list: nil, manager: manager) { _ in
            // Read this profile's membership marks for the new list; creating is not adding.
            openedAt = .now
            model.reload()
          }
        }
      }
      .task(id: TaskKey(query: query, owner: owner)) {
        openedAt = .now
        // A saved copy shows at once; one read for this sheet brings the latest marks.
        model.start(
          query: query, account: owner, reader: reading.reader, refresh: false,
          exposureActive: false, sceneActive: scenePhase == .active, path: reading.network.path)
        model.reload()
      }
      .onChange(of: scenePhase) {
        model.sceneActivity(scenePhase == .active, renderingID: model.renderingID)
      }
    }

    private var refreshFailed: Bool {
      if case .failed = model.state?.loads[.refresh] { return true }
      return model.phase == .failed
    }

    private func isMember(_ list: ListSummary) -> Bool? {
      ListPeopleProjection.overrides(
        for: list.id, owner: owner, managerOwner: manager.owner, membership: manager.membership
      )?[user.id] ?? list.isMember
    }

    private func row(_ list: ListSummary) -> some View {
      let member = isMember(list)
      return Button {
        guard let member else { return }
        ReadingHaptic.press.play(preferences)
        Task {
          await manager.changeMember(
            !member, user: user.id, list: list.id, owner: owner, profile: !member ? user : nil)
        }
      } label: {
        HStack(spacing: ReadingStyle.columnSpacing) {
          // The list's symbol, as its directory row shows it.
          EntityIcon(symbol: "list.bullet", size: ReadingStyle.smallAvatar)
          VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
            HStack(spacing: ReadingStyle.inlineGap) {
              Text(list.name).font(ReadingStyle.name)
              if list.isPrivate == true {
                Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
              }
            }
            if let members = list.memberCount {
              ReadingCount(value: members, noun: .members).font(ReadingStyle.metadata)
                .foregroundStyle(.secondary)
                .rollingCount(members)
            }
          }
          Spacer()
          MembershipMark(member: member, busy: manager.isBusy(list.id, user: user.id))
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .frame(minHeight: ReadingStyle.minimumTap)
      .disabled(
        member == nil || manager.isBusy(list.id, user: user.id)
          || !manager.canManage(list, owner: owner)
      )
      .accessibilityAddTraits(member == true ? .isSelected : [])
      .accessibilityIdentifier("list-membership-row")
    }
  }

  /// A list's membership mark: the circle, a spinner while X is asked, then the check (or the
  /// circle again). The spinner fades over the mark's place and the mark's symbol is replaced,
  /// not swapped in one frame.
  private struct MembershipMark: View {
    let member: Bool?
    let busy: Bool
    var body: some View {
      ZStack {
        if let member {
          Image(systemName: member ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(member ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .font(.title3)
            .symbolSwap(member)
            .opacity(busy ? 0 : 1)
        }
        if busy { ProgressView().transition(.opacity) }
      }
      .animation(ReadingStyle.fade, value: busy)
      .animation(ReadingStyle.fade, value: member == nil)
    }
  }
#endif
