import Foundation
import Observation
import RoostDomain
import RoostIdentity

/// One rendered placement, rather than a post shared by several timeline entries.
nonisolated struct ReadingZoomIdentity: Hashable, Sendable {
  nonisolated enum Content: Hashable, Sendable {
    case media(MediaIdentity)
  }
  let page: UUID
  let owner: AccountRef
  let entry: EntryIdentity
  let child: String
  let post: PostIdentity
  let content: Content
}

/// The page owns this lifetime. The gallery's zoom keeps only a weak reference, so a discarded
/// page cannot provide a source to a later gallery with the same remote ID.
@MainActor @Observable final class ReadingZoomScope {
  let id = UUID()
  let owner: AccountRef
  private(set) var valid = true
  init(owner: AccountRef) { self.owner = owner }
  func invalidate() { valid = false }
}
