import RoostDomain
import RoostIdentity
import SwiftUI

/// Shared by profile headers and server recommendation rows.
struct ProfileFollowButton: View {
  let user: UserRowModel
  let owner: AccountRef
  var identifier = "profile-follow"
  @Environment(\.socialActions.follows) private var follows
  @Environment(\.socialActions.userActions) private var actions
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.readingServices.actionConfirmation) private var confirmation
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var confirmingUnfollow = false
  private var target: FollowTarget { FollowTarget(owner: owner, user: user.id) }
  /// Only a block or unblock under way, or unknown, holds back following; a mute does not.
  private var blockChanging: Bool { actions?.blocking.contains(target) == true }
  private var unfollowTitle: Text {
    if let username = user.username { Text("Unfollow @\(username)?") } else { Text("Unfollow?") }
  }
  @ViewBuilder var body: some View {
    if let follows, follows.canDisplayControl(for: user, owner: owner),
      let following = follows.isFollowing(user, owner: owner)
    {
      let pending = follows.isPending(user, owner: owner)
      Group {
        if following {
          Button {
            confirmingUnfollow = true
          } label: {
            HStack {
              if pending { ProgressView() }
              Text("Following")
            }
          }
          .buttonStyle(.bordered)
          .alert(
            unfollowTitle, isPresented: $confirmingUnfollow
          ) {
            Button("Unfollow", role: .destructive) { follows.toggle(user, owner: owner) }
          }
        } else {
          Button {
            follows.requestFollow(
              user, owner: owner, confirmation: confirmation,
              required: preferences?.confirmFollow == true)
          } label: {
            HStack {
              if pending { ProgressView() }
              Text("Follow")
            }
          }
          .buttonStyle(.borderedProminent)
        }
      }
      .controlSize(.regular).disabled(pending || blockChanging)
      // Following and Follow trade places without a jump.
      .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: following)
      .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: pending)
      .accessibilityIdentifier(identifier)
      .onChange(of: target) { confirmingUnfollow = false }

    }
  }

}
