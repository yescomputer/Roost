import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

/// Shares the same pin controls on Home and detail pages. A list's eligibility comes from
/// its account-bound header, never its name or an optimistic Follow button value.
struct PinTimelineButton: View {
  let target: PinnedTimelineTarget
  let owner: AccountRef
  let pinning: PinningModel
  var list: ListSummary? = nil
  var readStartedAt: ContinuousClock.Instant? = nil
  @Environment(\.socialActions.listFollows) private var listFollows
  @Environment(\.readingServices.preferences) private var preferences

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
            if !pinning.isPinned(target) { confirmed() }
          }
        }
        .disabled(followPending || !pinning.canUnpin(target))
        .accessibilityIdentifier("unpin-" + kind)
      } else {
        Button {
          Task {
            guard eligible else { return }
            await pinning.pin(target, owner: owner, title: list?.name)
            if pinning.isPinned(target) { confirmed() }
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

extension PinTimelineButton {
  /// One success tap once X confirmed the change. The button sits in a menu that has closed by
  /// then, so the tap is played directly rather than by a view that is gone.
  fileprivate func confirmed() {
    #if canImport(UIKit)
      guard preferences?.haptics != false else { return }
      UINotificationFeedbackGenerator().notificationOccurred(.success)
    #endif
  }
}

/// A disabled pin action must explain which account-owned read is still needed. Reading the pins
/// stays quiet: only a wait, a save under way, or a read that failed speaks.
struct PinDirectoryStatus: View {
  let model: PinningModel
  var body: some View {
    if model.cooldown.waiting || model.busy || (!model.current && model.readFailure != nil)
      || (model.current && !model.complete)
    {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        LocalRequestCooldownNotice(cooldown: model.cooldown)
        if model.busy {
          StatusRow(working: Text("Saving order…"))
        } else if !model.current, model.readFailure != nil {
          StatusRow(
            tone: .failure, Text("Couldn't read the latest pinned timelines."),
            retry: RetryAction(
              disabled: model.cooldown.waiting, identifier: "pin-directory-retry"
            ) { model.requestFresh() })
        } else if model.current, !model.complete {
          StatusRow(
            tone: .failure,
            Text("Some pinned timelines could not be read. Refresh before changing their order."),
            retry: RetryAction(identifier: "pin-directory-retry") { model.requestFresh() })
        }
      }
    }
  }
}
