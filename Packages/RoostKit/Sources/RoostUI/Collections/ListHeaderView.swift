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
  @Environment(\.socialActions.listAppearance) private var appearance
  @Environment(\.socialActions.listManagement) private var management
  @Environment(\.socialActions.pinning) private var pinning
  @Environment(\.openRoute) private var openRoute
  @Environment(\.readingDisplay.typography) private var typography
  @State private var editing = false
  private struct AppearanceInput: Hashable {
    let owner: AccountRef
    let list: String
  }

  var body: some View {
    EntityHeader(
      banner: banner, pictureSize: EntityHeaderMetrics.iconSize,
      squarePictureCorner: EntityHeaderMetrics.iconCorner(size: EntityHeaderMetrics.iconSize)
    ) {
      EntityIcon(symbol: "list.bullet")
    } actions: { trailing in
      if trailing {
        moreMenu(.trailing)
        ListFollowButton(list: list, owner: owner, readStartedAt: readStartedAt)
      } else {
        ListFollowButton(list: list, owner: owner, readStartedAt: readStartedAt)
        moreMenu(.leading)
      }
    } identity: {
      VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
        EntityName(
          name: list.name, symbol: list.isPrivate == true ? "lock.fill" : nil,
          identifier: "list-name")
        if let owner = list.ownerUsername {
          routeLink(.user(.username(owner))) {
            Text("@\(owner)").font(.subheadline).foregroundStyle(.secondary)
              .overhangingTarget()
          }
          .buttonStyle(.plain).pointerHighlight()
        }
      }
    } details: {
      details
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("list-header")
    .task(id: AppearanceInput(owner: owner, list: list.id)) {
      await appearance?.loadIfNeeded(list.id, owner: owner)
    }
    .onChange(of: owner) { editing = false }
    .onChange(of: list.id) { editing = false }
    #if os(iOS)
      .sheet(isPresented: $editing) {
        if let management {
          ListEditorView(owner: owner, list: list, manager: management, completed: { _ in })
        }
      }
    #endif
  }

  /// The list's own banner, once its settings are read; X's default banner is not shown.
  private var banner: EntityBanner? {
    guard case .custom(_, let url) = appearance?.states[list.id]?.value?.banner,
      let resource = try? ImageVariantResolver.resolve(url)
    else { return nil }
    return EntityBanner(
      resource: resource, owner: owner, images: images, environment: environment,
      label: String(localized: "List banner"), identifier: "list-banner-image")
  }

  @ViewBuilder private var details: some View {
    // Reading the list's settings and pins stays quiet; only a failure or an unknown result
    // speaks. A pin confirms at the bottom of the page, as every write does.
    ListAppearanceNotice(listID: list.id, owner: owner)
    if let pinning, pinning.available, pinning.owner == owner {
      PinDirectoryStatus(model: pinning)
    }
    if let description = list.description?.trimmingCharacters(in: .whitespacesAndNewlines),
      !description.isEmpty
    {
      Text(description).font(typography.body)
        .readingLineSpacing(description, size: typography.bodySize).textSelection(.enabled)
    }
    if list.memberCount != nil || list.subscriberCount != nil {
      CountRow {
        if let members = list.memberCount {
          CountLink(
            value: members, noun: CountLink.members(members),
            route: management?.available == true ? .listMembers(list.id) : nil,
            identifier: "list-members-link")
        }
        if let followers = list.subscriberCount {
          CountLink(
            value: followers, noun: CountLink.followers(followers),
            route: .listFollowers(list.id), identifier: "list-followers-link")
        }
      }
    }
  }

  @ViewBuilder private func moreMenu(_ edge: Alignment) -> some View {
    if appearance?.available == true
      || (management?.available == true && list.ownerID == owner.id.userID)
      || pinning?.available == true
    {
      EntityMoreMenu(alignment: edge, identifier: "list-more-actions") {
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
      }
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
