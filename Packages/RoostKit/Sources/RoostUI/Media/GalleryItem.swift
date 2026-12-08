import Foundation
import Observation
import RoostDomain
import RoostIdentity

/// A presentation freezes one post's collection. Selection is always a media identity.
@MainActor @Observable final class GalleryItem: Identifiable {
  let id = UUID()
  let collection: [Media]
  let owner: AccountRef
  let post: PostIdentity?
  let appearance: PostAppearance?
  let initialID: MediaIdentity
  // Freeze the original placement: changing a sheet's zoom source during an interactive
  // page swipe can interrupt UIKit's paging transition.
  let source: ReadingZoomSource?
  let playbackContext: MediaPlaybackContext?
  /// A local one-view reveal grants viewing in the gallery without authorizing export or saving.
  let revealed: Bool
  var selectedID: MediaIdentity
  private var qualityChoices: [MediaIdentity: VideoQuality] = [:]
  func playbackQuality(fallback: VideoQuality) -> VideoQuality {
    qualityChoices[media.id] ?? fallback
  }
  func selectQuality(_ quality: VideoQuality) { qualityChoices[media.id] = quality }
  /// The opening post's access, already checked where the gallery opened. The gallery shows
  /// the media with it until the validator answers.
  let viewingAccess: MediaAccess
  init(
    media: Media, owner: AccountRef, source: ReadingZoomSource? = nil, collection: [Media]? = nil,
    post: PostIdentity? = nil, appearance: PostAppearance? = nil,
    playbackContext: MediaPlaybackContext? = nil, revealed: Bool = false,
    access: MediaAccess = MediaAccess(warning: nil, isRevealed: false)
  ) {
    viewingAccess = access
    var seen = Set<MediaIdentity>()
    var snapshot = (collection ?? [media]).filter { seen.insert($0.id).inserted }
    if !snapshot.contains(where: { $0.id == media.id }) { snapshot.append(media) }
    self.collection = snapshot
    self.owner = owner
    self.post = post
    self.appearance = appearance ?? post.map { PostAppearance(post: $0) }
    self.initialID = media.id
    self.selectedID = media.id
    self.source = source
    self.playbackContext = playbackContext
    self.revealed = revealed
  }
  var media: Media { collection.first { $0.id == selectedID } ?? collection[0] }
  var index: Int { collection.firstIndex { $0.id == selectedID } ?? 0 }
  func move(by offset: Int) {
    let next = index + offset
    guard collection.indices.contains(next) else { return }
    selectedID = collection[next].id
  }
}
