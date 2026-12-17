import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// The top of a list's page, from the list read by ID. Counts appear only when X states them;
/// Follow or Following appears once X has said which it is.
struct ListHeaderView: View {
  let list: ListSummary
  let owner: AccountRef
  let readStartedAt: ContinuousClock.Instant?
  let images: any ImageLoading
  let environment: MediaEnvironment
  @Environment(\.socialActions.listFollows) private var listFollows
  @Environment(\.socialActions.listAppearance) private var appearance
  @Environment(\.socialActions.listManagement) private var management
  @Environment(\.socialActions.pinning) private var pinning
  @Environment(\.openRoute) private var openRoute
  /// A pin write under way holds back only this list, and only while it is pinned.
  private var pinWriting: Bool {
    pinning?.busy == true && pinning?.isPinned(.list(list.id)) == true
  }
  @Environment(\.dynamicTypeSize) private var dynamicType
  @State private var confirmingUnfollow = false
  @State private var editing = false
  @State private var bannerPhase = ImagePresentationPhase.idle
  @State private var bannerRetry = UUID()
  private struct AppearanceInput: Hashable {
    let owner: AccountRef
    let list: String
  }

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      if case .custom(_, let url) = appearance?.states[list.id]?.value?.banner {
        // The ordinary account-aware image loader supplies X media; no separate network path.
        if let resource = try? ImageVariantResolver.resolve(url) {
          RemoteImage(
            request: ImageRequest(
              resource: resource, access: .account(owner), environment: environment,
              maximumDimension: 1200), loader: images, contentMode: .fill,
            showsRetryControl: false, imageLabel: String(localized: "List banner"),
            onPhaseChange: { bannerPhase = $0 }
          )
          .id(bannerRetry)
          .aspectRatio(3, contentMode: .fit).clipped().accessibilityIdentifier("list-banner-image")
          if bannerPhase == .failed {
            Button {
              bannerRetry = UUID()
            } label: {
              Label("Retry image", systemImage: "arrow.clockwise")
                .frame(minHeight: ReadingStyle.minimumTap).contentShape(Rectangle())
            }.accessibilityIdentifier("list-banner-retry")
          }
        }
      }
      let layout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
      layout {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Text(list.name).font(.headline)
          if list.isPrivate == true {
            Image(systemName: "lock.fill").font(.subheadline)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        followButton
        moreMenu
      }
      ListAppearanceNotice(listID: list.id, owner: owner)
      if let pinning, pinning.available, pinning.owner == owner {
        PinDirectoryStatus(model: pinning)
        if let confirmation = pinning.confirmation, confirmation.target == .list(list.id) {
          Label {
            Text(confirmation.pinned ? "Pinned to Home" : "Unpinned from Home")
          } icon: {
            Image(systemName: "checkmark.circle").accessibilityHidden(true)
          }
          .font(.callout).accessibilityElement(children: .combine)
          .accessibilityIdentifier("list-pin-confirmed")
        }
      }
      if let description = list.description,
        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        Text(description).textSelection(.enabled)
      }
      if list.ownerUsername != nil || list.memberCount != nil || list.subscriberCount != nil {
        // "@owner  12 Members  3 Followers" on one line, wrapping when it must. Each 44 pt
        // target hangs above and below the line instead of setting its height.
        FlowLayout(spacing: 16, lineSpacing: 8) {
          if let owner = list.ownerUsername {
            routeLink(.user(.username(owner))) {
              Text("@\(owner)").foregroundStyle(.secondary).overhangingTarget()
            }
            .buttonStyle(.plain).pointerHighlight()
          }
          if let members = list.memberCount {
            if management?.available == true {
              routeLink(.listMembers(list.id)) {
                count(members, noun: .members).overhangingTarget()
              }
              .buttonStyle(.plain).accessibilityIdentifier("list-members-link")
            } else {
              count(members, noun: .members)
            }
          }
          if let followers = list.subscriberCount {
            routeLink(.listFollowers(list.id)) {
              count(followers, noun: .followers).overhangingTarget()
            }
            .buttonStyle(.plain).accessibilityIdentifier("list-followers-link")
          }
        }.font(ReadingStyle.metadata)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("list-header")
    .task(id: AppearanceInput(owner: owner, list: list.id)) {
      await appearance?.loadIfNeeded(list.id, owner: owner)
    }
    .task(id: pinning?.revision) {
      guard let pinning, pinning.owner == owner,
        pinning.confirmation?.target == .list(list.id)
      else { return }
      let revision = pinning.revision
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled, pinning.revision == revision else { return }
      clearPinConfirmation()
    }
    .onAppear { clearPinConfirmation() }
    .onDisappear { clearPinConfirmation() }
    .onChange(of: owner) {
      confirmingUnfollow = false
      editing = false
    }
    .onChange(of: list.id) {
      confirmingUnfollow = false
      editing = false
    }
    #if os(iOS)
      .sheet(isPresented: $editing) {
        if let management {
          ListEditorView(owner: owner, list: list, manager: management, completed: { _ in })
        }
      }
    #endif
  }

  private func clearPinConfirmation() {
    guard pinning?.owner == owner, pinning?.confirmation?.target == .list(list.id) else { return }
    pinning?.confirmation = nil
  }

  @ViewBuilder private var moreMenu: some View {
    if appearance?.available == true
      || (management?.available == true && list.ownerID == owner.id.userID)
      || pinning?.available == true
    {
      Menu {
        if let pinning, pinning.available {
          PinTimelineButton(
            target: .list(list.id), owner: owner, pinning: pinning, list: list,
            readStartedAt: readStartedAt)
        }
        #if os(iOS)
          if let management, management.available, list.ownerID == owner.id.userID {
            Divider()
            Button("Edit list", systemImage: "pencil") { editing = true }
              .disabled(!management.canManage(list, owner: owner))
              .accessibilityIdentifier("list-edit-open")
          }
        #endif
        // Dividers rather than sections, which would drop the items' identifiers.
        Divider()
        ListAppearanceActions(listID: list.id, owner: owner)
      } label: {
        Label("More", systemImage: "ellipsis")
          .labelStyle(.iconOnly).frame(
            minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
      }
      .foregroundStyle(PostActionBar.actionColor)
      .accessibilityIdentifier("list-more-actions")
    }
  }

  @ViewBuilder private var followButton: some View {
    if let listFollows, listFollows.available,
      let listOwner = list.ownerID, listOwner != owner.id.userID,
      let following = listFollows.isFollowing(list, owner: owner, readStartedAt: readStartedAt)
    {
      Group {
        if following {
          Button {
            confirmingUnfollow = true
          } label: {
            Text("Following")
          }
          .buttonStyle(.bordered)
          .alert(
            "Unfollow this list?", isPresented: $confirmingUnfollow
          ) {
            Button("Unfollow", role: .destructive) { change(false) }
          } message: {
            Text("X also unpins it from Home.")
          }
        } else {
          Button {
            change(true)
          } label: {
            Text("Follow")
          }.buttonStyle(.borderedProminent)
        }
      }
      .controlSize(.regular)
      .disabled(
        pinWriting || !listFollows.canChange(list, owner: owner, readStartedAt: readStartedAt)
      )
      .accessibilityIdentifier("list-follow")

    }
  }

  private func change(_ desired: Bool) {
    guard let listFollows else { return }
    Task {
      // Only a pinned list's unfollow touches the pins being written; any other proceeds.
      guard desired || !pinWriting else { return }
      await listFollows.setFollowing(
        desired, list: list, owner: owner, readStartedAt: readStartedAt)
    }
  }

  private func count(_ value: Int, noun: ReadingCountNoun) -> some View {
    HStack(spacing: 4) {
      ReadingCount(value: value).bold()
      Text(noun.title(for: value)).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private func routeLink<Label: View>(
    _ route: AppRoute, @ViewBuilder label: () -> Label
  ) -> some View {
    if let openRoute {
      Button(action: { openRoute.open(route) }, label: label)
    } else {
      NavigationLink(value: route, label: label)
    }
  }
}

/// Follow or Following beside a list in a directory, once X has said which it is. Unfollowing
/// asks first, as on the list's own page.
struct ListRowFollowButton: View {
  let list: ListSummary
  let owner: AccountRef
  let readStartedAt: ContinuousClock.Instant?
  @Environment(\.socialActions.listFollows) private var listFollows
  @Environment(\.socialActions.pinning) private var pinning
  /// A pin write under way holds back only this list, and only while it is pinned.
  private var pinWriting: Bool {
    pinning?.busy == true && pinning?.isPinned(.list(list.id)) == true
  }
  @State private var confirmingUnfollow = false

  var body: some View {
    if let listFollows, listFollows.available, let listOwner = list.ownerID,
      listOwner != owner.id.userID,
      let following = listFollows.isFollowing(list, owner: owner, readStartedAt: readStartedAt)
    {
      Group {
        if listFollows.isPending(list.id, owner: owner) {
          ProgressView()
        } else if following {
          Button {
            confirmingUnfollow = true
          } label: {
            Text("Following")
          }.buttonStyle(.bordered)
        } else {
          Button {
            change(true)
          } label: {
            Text("Follow")
          }.buttonStyle(.borderedProminent)
        }
      }
      .controlSize(.small).fixedSize()
      .disabled(
        pinWriting || !listFollows.canChange(list, owner: owner, readStartedAt: readStartedAt)
      )
      .accessibilityIdentifier("list-row-follow")
      .alert("Unfollow this list?", isPresented: $confirmingUnfollow) {
        Button("Unfollow", role: .destructive) { change(false) }
      } message: {
        Text("X also unpins it from Home.")
      }
    }
  }

  private func change(_ desired: Bool) {
    guard let listFollows else { return }
    Task {
      // Only a pinned list's unfollow touches the pins being written; any other proceeds.
      guard desired || !pinWriting else { return }
      await listFollows.setFollowing(
        desired, list: list, owner: owner, readStartedAt: readStartedAt)
    }
  }
}
