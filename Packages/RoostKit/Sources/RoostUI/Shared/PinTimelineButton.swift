import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

/// Shares the same pin controls on Home and detail pages. A list's eligibility comes from
/// its account-bound header, never its name or an optimistic Follow button value.
struct PinTimelineButton: View {
  let target: PinnedTimelineTarget
  let owner: AccountRef
  let pinning: PinningModel
  var list: ListSummary? = nil
  var readStartedAt: ContinuousClock.Instant? = nil
  @Environment(\.socialActions.listFollows) private var listFollows

  private var kind: String {
    switch target {
    case .list: "list"
    case .community: "community"
    case .tag: "topic"
    }
  }

  private var followPending: Bool {
    if case .list(let id) = target { return listFollows?.isPending(id, owner: owner) == true }
    return false
  }

  private var eligible: Bool {
    if case .list(let id) = target {
      guard let list, list.id == id else { return false }
      return listFollows?.canPin(list, owner: owner, readStartedAt: readStartedAt) == true
    }
    return true
  }

  private var needsFollow: Bool {
    guard let list, let listOwner = list.ownerID, listOwner != owner.id.userID else { return false }
    return listFollows?.isFollowing(list, owner: owner, readStartedAt: readStartedAt) == false
  }

  var body: some View {
    if pinning.available {
      if pinning.isPinned(target) {
        Button("Unpin from Home", systemImage: "pin.slash") {
          Task {
            guard !followPending else { return }
            await pinning.unpin(target, owner: owner)
          }
        }
        .disabled(followPending || !pinning.canUnpin(target))
        .accessibilityIdentifier("unpin-" + kind)
      } else {
        Button {
          Task {
            guard eligible else { return }
            await pinning.pin(target, owner: owner, title: list?.name)
          }
        } label: {
          Label(
            needsFollow ? "Follow this list to pin it to Home." : "Pin to Home", systemImage: "pin")
        }
        .disabled(!eligible || !pinning.canPin(target, owner: owner))
        .accessibilityIdentifier("pin-" + kind)
      }
    }
  }
}

/// A disabled pin action must explain which account-owned read is still needed.
struct PinDirectoryStatus: View {
  let model: PinningModel
  var body: some View {
    if model.cooldown.waiting || model.busy || !model.current || !model.complete {
      VStack(alignment: .leading, spacing: 6) {
        LocalRequestCooldownNotice(cooldown: model.cooldown)
        if model.busy {
          ProgressView("Saving order…")
        } else if !model.current {
          if model.readFailure != nil {
            Text("Couldn't read the latest pinned timelines.")
            Button {
              model.requestFresh()
            } label: {
              Text("Retry").minimumTapTarget(alignment: .leading)
            }.disabled(model.cooldown.waiting)
              .accessibilityIdentifier("pin-directory-retry")
          } else {
            ProgressView("Reading pinned timelines…")
          }
        } else if !model.complete {
          Text("Some pinned timelines could not be read. Refresh before changing their order.")
          Button {
            model.requestFresh()
          } label: {
            Text("Retry").minimumTapTarget(alignment: .leading)
          }
          .accessibilityIdentifier("pin-directory-retry")
        }
      }.font(.callout)
    }
  }
}
