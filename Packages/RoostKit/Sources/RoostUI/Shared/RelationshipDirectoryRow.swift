import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Directory membership and the fresh relationship are separate. Confirmed removal changes
/// the shared relationship; the row stays until this directory is refreshed.
struct RelationshipDirectoryRow: View {
  let user: UserRowModel
  let owner: AccountRef
  let directory: RelationshipDirectory
  let images: any ImageLoading
  let environment: MediaEnvironment
  @Environment(\.socialActions.userActions) private var actions
  private var target: FollowTarget { FollowTarget(owner: owner, user: user.id) }
  private var value: Bool? { directory == .blocked ? user.blocked : user.muted }
  private var pending: Bool { actions?.pending.contains(target) == true }
  private var failed: Bool { actions?.uncertain.contains(target) == true }

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      // As on X, Unblock or Unmute ends the account's own row instead of a row below it.
      UserRow(
        user: user, owner: owner, images: images, environment: environment,
        route: .user(.id(user.id)), identifier: "relationship-directory-user"
      ) {
        trailingControl
      }
      if failed {
        StatusRow(tone: .unknown, Text("Couldn't confirm account status."), retry: retry)
      } else if value == false, !pending {
        StatusRow(
          tone: .success,
          directory == .blocked ? Text("No longer blocked") : Text("No longer muted"))
      }
      if actions?.unsaved.contains(target) == true {
        StatusRow(
          tone: .failure,
          Text("The account status was confirmed, but could not be saved on this device."))
      }
    }
  }

  /// Checks the account status again, beside the message that it couldn't be confirmed.
  private var retry: RetryAction? {
    guard !pending, let actions, actions.available, user.id.userID != owner.id.userID else {
      return nil
    }
    return RetryAction(identifier: "relationship-directory-check") {
      actions.refresh(user: user, owner: owner)
    }
  }

  /// Unblock or Unmute in the follow button's family, with its spinner while X is asked. A
  /// failed check retries from its message under the account instead.
  @ViewBuilder private var trailingControl: some View {
    if let actions, actions.available, user.id.userID != owner.id.userID, !failed,
      value == true || pending
    {
      // Undone from the account's own menu, so it applies without a second question.
      StatefulFollowButton(
        title: directory == .blocked ? "Unblock" : "Unmute", prominent: false, pending: pending,
        identifier: "relationship-directory-remove"
      ) {
        actions.change(directory == .blocked ? .unblock : .unmute, user: user, owner: owner)
      }
      .disabled(pending)
    }
  }
}
