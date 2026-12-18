import Foundation
import Observation
import RoostDomain
import RoostIdentity

struct ShellMediaSaveNotice {
  let id = UUID()
  let presentation: MediaSavePresentation
  let owner: AccountRef
  let tab: AppTab
}

/// A post deletion X refused, kept with the tab it was started from so Retry stays there.
struct ShellFailedDeletion {
  let post: PostRowModel
  let owner: AccountRef
  let tab: AppTab
}

/// On-device drafts removed from Drafts and not yet deleted: the notice offers Undo until
/// Drafts closes, when the removal is committed.
struct DraftRemovalNotice {
  let id = UUID()
  let list: DraftListModel
}

/// Per-scene coordinator for bottom notices. Only one notice can be active at a time;
/// presenting a new notice replaces any earlier one automatically.
@MainActor @Observable final class NoticeHost {
  enum ActiveNotice {
    case result(PostResultNotice)
    case failedDeletion(ShellFailedDeletion)
    case mediaSave(ShellMediaSaveNotice)
    case draftRemoval(DraftRemovalNotice)
  }

  private(set) var active: ActiveNotice? { didSet { revision &+= 1 } }
  /// Counts every change of notice, so the bottom host animates one replacing another.
  private(set) var revision = 0
  var retryingDeletion = false
  /// Home shows For You without the saved topic choices; Home's notice host reports it.
  var homeTopicFallback = false

  var resultNotice: PostResultNotice? {
    get {
      if case .result(let notice) = active { return notice }
      return nil
    }
    set {
      if let newValue {
        active = .result(newValue)
      } else if case .result = active {
        active = nil
      }
    }
  }

  var failedDeletion: ShellFailedDeletion? {
    get {
      if case .failedDeletion(let failure) = active { return failure }
      return nil
    }
    set {
      if let newValue {
        active = .failedDeletion(newValue)
      } else if case .failedDeletion = active {
        active = nil
      }
    }
  }

  var mediaSave: ShellMediaSaveNotice? {
    get {
      if case .mediaSave(let notice) = active { return notice }
      return nil
    }
    set {
      if let newValue {
        active = .mediaSave(newValue)
      } else if case .mediaSave = active {
        active = nil
      }
    }
  }

  var draftRemoval: DraftRemovalNotice? {
    get {
      if case .draftRemoval(let notice) = active { return notice }
      return nil
    }
    set {
      if let newValue {
        active = .draftRemoval(newValue)
      } else if case .draftRemoval = active {
        active = nil
      }
    }
  }

  func clear() {
    active = nil
    retryingDeletion = false
  }
}
