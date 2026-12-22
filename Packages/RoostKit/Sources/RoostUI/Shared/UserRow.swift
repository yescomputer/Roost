import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

/// One account as a row, wherever accounts are listed (recommendations, followers and blocked
/// directories, list members, conversations): the 40 pt avatar, the name, the handle and one
/// optional detail in the reading type, and an action at the row's end. The avatar and text open
/// `route` when one is given, across the whole width up to the action; the action keeps its own
/// target. At accessibility sizes the text goes under the avatar, and the action under the text.
struct UserRow<Detail: View, Trailing: View>: View {
  let name: String
  var verified = false
  let username: String?
  let avatar: URL?
  let owner: AccountRef
  /// Nil where no image loader is at hand (an editor's preview); the avatar is then its
  /// placeholder.
  let images: (any ImageLoading)?
  let environment: MediaEnvironment
  /// Where the avatar and text lead; nil when the caller wraps the row in a link of its own.
  var route: AppRoute? = nil
  var identifier = "user-row"
  @ViewBuilder let detail: Detail
  @ViewBuilder let trailing: Trailing
  @Environment(\.openRoute) private var openRoute
  @Environment(\.readingDisplay.typography) private var typography
  @Environment(\.dynamicTypeSize) private var dynamicType

  var body: some View {
    let layout =
      dynamicType.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingStyle.columnSpacing))
      : AnyLayout(HStackLayout(alignment: .top, spacing: ReadingStyle.columnSpacing))
    layout {
      if let route {
        link(route)
      } else {
        identity
      }
      // The action centres on the avatar, level with the name and handle beside it.
      trailing.frame(minHeight: ReadingStyle.avatar)
    }
  }

  @ViewBuilder private func link(_ route: AppRoute) -> some View {
    Group {
      if let openRoute {
        Button(action: { openRoute.open(route) }) { identity }
      } else {
        NavigationLink(value: route) { identity }
      }
    }
    .buttonStyle(.plain).pointerHighlight()
    .accessibilityIdentifier(identifier)
  }

  private var identity: some View {
    let layout =
      dynamicType.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingStyle.columnSpacing))
      : AnyLayout(HStackLayout(alignment: .top, spacing: ReadingStyle.columnSpacing))
    return layout {
      if let images {
        ReadingAvatar(url: avatar, owner: owner, images: images, environment: environment)
      } else {
        Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
          .frame(width: ReadingStyle.avatar, height: ReadingStyle.avatar)
          .hairline(in: Circle())
      }
      VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
        HStack(alignment: .firstTextBaseline, spacing: PostRowMetrics.headerNameBadgeSpacing) {
          Text(verbatim: name).font(typography.name).lineLimit(1)
          VerifiedBadge(verified: verified, font: typography.caption)
        }
        if let username {
          Text("@\(username)").font(typography.metadata).foregroundStyle(.secondary)
            .lineLimit(1)
        }
        detail.font(typography.metadata).lineLimit(2)
      }
      .multilineTextAlignment(.leading)
    }
    .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
    .contentShape(Rectangle())
  }
}

/// X's verified mark after an account's name, wherever the name heads something: a post, a row
/// of accounts, a profile. It follows the reader's badge setting.
struct VerifiedBadge: View {
  let verified: Bool
  let font: Font
  @Environment(\.readingServices.preferences) private var preferences
  var body: some View {
    if verified, preferences?.showVerificationBadge != false {
      Text(Image(systemName: "checkmark.seal.fill")).font(font)
        .foregroundStyle(ReadingStyle.verifiedBadge)
        .fixedSize()
        .accessibilityLabel(Text("Verified"))
        .accessibilityIdentifier("author-verified-badge")
    }
  }
}

/// The hairline under every row of a list of accounts, the one a timeline row ends with: the
/// full reading column, so recommendations, search results, followers and list members divide
/// alike whether each account is a row of its own or one of a module's accounts.
struct UserRowDivider: View {
  var body: some View {
    Divider().frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity)
  }
}

extension TimelineEntryRow {
  /// Whether a hairline goes above the child at `index`: between two accounts, lists,
  /// communities or trends of one module (Who to follow, list search results, Trending), which
  /// read as separate rows.
  nonisolated func dividesRow(before index: Int) -> Bool {
    guard index > 0, index < children.count else { return false }
    switch (children[index - 1].content, children[index].content) {
    case (.user, .user), (.list, .list), (.community, .community), (.trend, .trend): return true
    default: return false
    }
  }
}

/// A user's bio under the handle, when the account has one.
struct UserRowBio: View {
  let bio: String?
  var body: some View {
    // The row opens the account, so its bio's links are only text, shortened as on the profile.
    if let bio, !bio.isEmpty { Text(verbatim: ProfileBio.rendered(bio).text) }
  }
}

extension UserRow where Detail == UserRowBio {
  /// An account read from X, with its bio as the row's detail.
  init(
    user: UserRowModel, owner: AccountRef, images: any ImageLoading,
    environment: MediaEnvironment, route: AppRoute? = nil, identifier: String = "user-row",
    @ViewBuilder trailing: () -> Trailing
  ) {
    self.init(
      name: user.name, verified: user.verified == true, username: user.username,
      avatar: user.avatar, owner: owner,
      images: images, environment: environment, route: route, identifier: identifier,
      detail: { UserRowBio(bio: user.bio) }, trailing: trailing)
  }
}

/// The one look for a button that changes a relationship in place: Follow and Following, Join
/// and Joined, adding and removing a list member, Unblock and Unmute. Every one is the same
/// regular capsule, so they read as one family wherever they end a row or a header. The call to
/// act (Follow, Join, Add) is prominent; a relationship already held, or undoing one, is bordered.
/// While X is asked, a spinner takes the title's place inside the capsule, which keeps its size;
/// the change of state moves with `ReadingStyle.motion`. The reader's tap is felt once, as it
/// happens (`ReadingHaptic.press`); X's answer, a read-back or a rollback is not. A tap that only
/// asks first (`asks`: Unfollow, Leave, rules to accept) leaves the tap to the answer.
struct StatefulFollowButton: View {
  let title: LocalizedStringKey
  let prominent: Bool
  var pending = false
  var asks = false
  let identifier: String
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.readingServices.preferences) private var preferences

  var body: some View {
    // One capsule that fills in or empties and takes the new title's width, rather than two
    // buttons of different widths crossfading.
    Button(action: press) { label }
      .buttonStyle(FollowCapsuleStyle(prominent: prominent))
      .fixedSize()
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: prominent)
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: pending)
      .accessibilityIdentifier(identifier)
  }

  private func press() {
    if !asks { ReadingHaptic.press.play(preferences) }
    action()
  }

  private var label: some View {
    Text(title).opacity(pending ? 0 : 1)
      .overlay {
        if pending { ProgressView().controlSize(.small).accessibilityHidden(true) }
      }
      .accessibilityLabel(Text(title))
  }
}

/// The look of the system's regular capsule buttons, `.borderedProminent` when `prominent` and
/// `.bordered` otherwise, drawn as one view so a change between them can animate: the tint
/// fades over the plain fill and the title's colour with it.
private struct FollowCapsuleStyle: ButtonStyle {
  let prominent: Bool
  func makeBody(configuration: Configuration) -> some View {
    Capsule(configuration: configuration, prominent: prominent)
  }
  private struct Capsule: View {
    let configuration: Configuration
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
      let filled = prominent && isEnabled
      configuration.label
        .foregroundStyle(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
        .overlay {
          configuration.label.foregroundStyle(.white).opacity(filled ? 1 : 0)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, FollowCapsuleMetrics.horizontalPadding)
        .frame(minHeight: FollowCapsuleMetrics.height)
        .background {
          ZStack {
            SwiftUI.Capsule().fill(.fill.secondary)
            SwiftUI.Capsule().fill(.tint).opacity(filled ? 1 : 0)
          }
        }
        .contentShape(SwiftUI.Capsule())
        // As the system's: dimmed at once under the finger, back with a fade.
        .opacity(configuration.isPressed ? FollowCapsuleMetrics.pressedOpacity : 1)
        .animation(
          configuration.isPressed ? nil : ReadingStyle.fade, value: configuration.isPressed)
    }
  }
}

private nonisolated enum FollowCapsuleMetrics {
  /// The regular control size's capsule, as `.bordered` draws it.
  static let height: CGFloat = 34
  static let horizontalPadding: CGFloat = 12
  /// The dim of a press, as on the app's other tappable content (`ReadingPress`).
  static let pressedOpacity: CGFloat = 0.6
}

/// Follow or Following for an account, once X has said which it is. Unfollowing asks first.
struct UserFollowButton: View {
  let user: UserRowModel
  let owner: AccountRef
  var identifier = "profile-follow"
  @Environment(\.socialActions.follows) private var follows
  @Environment(\.socialActions.userActions) private var actions
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.readingServices.actionConfirmation) private var confirmation
  @State private var confirmingUnfollow = false
  private var target: FollowTarget { FollowTarget(owner: owner, user: user.id) }
  /// Only a block or unblock under way, or unknown, holds back following; a mute does not.
  private var blockChanging: Bool { actions?.blocking.contains(target) == true }
  private var unfollowTitle: Text {
    if let username = user.username { Text("Unfollow @\(username)?") } else { Text("Unfollow?") }
  }

  var body: some View {
    if let follows, follows.canDisplayControl(for: user, owner: owner),
      let following = follows.isFollowing(user, owner: owner)
    {
      let pending = follows.isPending(user, owner: owner)
      StatefulFollowButton(
        title: following ? "Following" : "Follow", prominent: !following, pending: pending,
        asks: following || preferences?.confirmFollow == true, identifier: identifier
      ) {
        if following {
          confirmingUnfollow = true
        } else {
          follows.requestFollow(
            user, owner: owner, confirmation: confirmation,
            required: preferences?.confirmFollow == true)
        }
      }
      .disabled(pending || blockChanging)
      .alert(unfollowTitle, isPresented: $confirmingUnfollow) {
        Button("Unfollow", role: .destructive) {
          ReadingHaptic.press.play(preferences)
          follows.toggle(user, owner: owner)
        }
      }
      .onChange(of: target) { confirmingUnfollow = false }
    }
  }
}

/// Follow or Following for a list, on its page or beside it in a directory, once X has said
/// which it is. Unfollowing asks first, since X also unpins the list from Home.
struct ListFollowButton: View {
  let list: ListSummary
  let owner: AccountRef
  let readStartedAt: ContinuousClock.Instant?
  var identifier = "list-follow"
  @Environment(\.socialActions.listFollows) private var listFollows
  @Environment(\.socialActions.pinning) private var pinning
  @Environment(\.readingServices.preferences) private var preferences
  @State private var confirmingUnfollow = false
  /// A pin write under way holds back only this list, and only while it is pinned.
  private var pinWriting: Bool {
    pinning?.busy == true && pinning?.isPinned(.list(list.id)) == true
  }

  var body: some View {
    if let listFollows, listFollows.available, let listOwner = list.ownerID,
      listOwner != owner.id.userID,
      let following = listFollows.isFollowing(list, owner: owner, readStartedAt: readStartedAt)
    {
      StatefulFollowButton(
        title: following ? "Following" : "Follow", prominent: !following,
        pending: listFollows.isPending(list.id, owner: owner), asks: following,
        identifier: identifier
      ) {
        if following { confirmingUnfollow = true } else { change(true) }
      }
      .disabled(
        pinWriting || !listFollows.canChange(list, owner: owner, readStartedAt: readStartedAt)
      )
      .alert("Unfollow this list?", isPresented: $confirmingUnfollow) {
        Button("Unfollow", role: .destructive) {
          ReadingHaptic.press.play(preferences)
          change(false)
        }
      } message: {
        Text("X also unpins it from Home.")
      }
      .onChange(of: list.id) { confirmingUnfollow = false }
      .onChange(of: owner) { confirmingUnfollow = false }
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
