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
  @Environment(\.openRoute) private var openRoute
  private var target: FollowTarget { FollowTarget(owner: owner, user: user.id) }
  private var value: Bool? { directory == .blocked ? user.blocked : user.muted }
  private var pending: Bool { actions?.pending.contains(target) == true }
  private var failed: Bool { actions?.uncertain.contains(target) == true }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      // As on X, Unblock or Unmute ends the account's own row instead of a row below it.
      HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
        Group {
          if let openRoute {
            Button(action: { openRoute.open(.user(.id(user.id))) }) { userContent }
          } else {
            NavigationLink(value: AppRoute.user(.id(user.id))) { userContent }
          }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("relationship-directory-user")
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

  @ViewBuilder private var trailingControl: some View {
    if pending {
      ProgressView().frame(minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
    } else if let actions, actions.available, user.id.userID != owner.id.userID {
      // A failed check retries from its message under the account instead.
      if !failed, value == true {
        // Undone from the account's own menu, so it applies without a second question.
        Button {
          actions.change(directory == .blocked ? .unblock : .unmute, user: user, owner: owner)
        } label: {
          Text(directory == .blocked ? "Unblock" : "Unmute").minimumTapTarget()
        }
        .fixedSize()
        .accessibilityIdentifier("relationship-directory-remove")
      }
    }
  }

  private var userContent: some View {
    HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
      ReadingAvatar(url: user.avatar, owner: owner, images: images, environment: environment)
      VStack(alignment: .leading, spacing: 2) {
        Text(user.name).font(ReadingStyle.name).lineLimit(1)
        if let name = user.username {
          Text("@\(name)").font(ReadingStyle.metadata).foregroundStyle(.secondary).lineLimit(1)
        }
        if let bio = user.bio { Text(bio).font(ReadingStyle.metadata).lineLimit(2) }
      }
    }
    .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
    .contentShape(Rectangle())
  }
}
