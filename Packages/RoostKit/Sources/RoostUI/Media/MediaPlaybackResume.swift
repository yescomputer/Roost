import Foundation
import Observation
import RoostDomain
import RoostIdentity
import SwiftUI

nonisolated struct MediaPlaybackPlacement: Hashable, Sendable {
  let entry: EntryIdentity
  let child: String
  let post: PostIdentity
}

nonisolated struct MediaPlaybackVersion: Equatable, Sendable {
  let kind: MediaKind
  let variants: [MediaVariant]
  let duration: Int?
  init(_ media: Media) {
    kind = media.kind
    variants = media.variants
    duration = media.durationMilliseconds
  }
}

nonisolated struct MediaPlaybackPosition: Equatable, Sendable {
  let seconds: Double
  let paused: Bool
}

/// The page keeps only scalar progress, never players or media bytes. Its budget follows the
/// existing timeline window and four ordinary attachments per post; oldest records leave first.
@MainActor @Observable final class MediaPlaybackResumeScope {
  let owner: AccountRef
  private(set) var generation = UUID()
  private(set) var active = true
  @ObservationIgnored private var records: [Key: Record] = [:]
  @ObservationIgnored private var order: [Key] = []
  private struct Key: Hashable {
    let placement: MediaPlaybackPlacement
    let media: MediaIdentity
  }
  private struct Record {
    let version: MediaPlaybackVersion
    var position: MediaPlaybackPosition?
  }
  static let maximumRecords = TimelineWindow.maximumItems * 4

  init(owner: AccountRef) { self.owner = owner }
  func activate() {
    guard !active else { return }
    generation = UUID()
    active = true
  }
  func invalidate() {
    active = false
    generation = UUID()
    records.removeAll()
    order.removeAll()
  }
  func context(_ placement: MediaPlaybackPlacement) -> MediaPlaybackContext {
    MediaPlaybackContext(scope: self, generation: generation, placement: placement)
  }
  fileprivate func position(
    _ context: MediaPlaybackContext, media: Media, owner: AccountRef
  ) -> MediaPlaybackPosition? {
    guard accepts(context, owner: owner) else { return nil }
    let key = Key(placement: context.placement, media: media.id)
    let version = MediaPlaybackVersion(media)
    if records[key]?.version != version { records[key] = Record(version: version) }
    order.removeAll { $0 == key }
    order.append(key)
    while order.count > Self.maximumRecords { records.removeValue(forKey: order.removeFirst()) }
    return records[key]?.position
  }
  fileprivate func save(
    _ position: MediaPlaybackPosition, context: MediaPlaybackContext, media: Media,
    owner: AccountRef
  ) {
    guard accepts(context, owner: owner), position.seconds.isFinite, position.seconds >= 0 else {
      return
    }
    let key = Key(placement: context.placement, media: media.id)
    // A replaced version or an evicted/invalidated occurrence cannot be revived by a late stop.
    guard records[key]?.version == MediaPlaybackVersion(media) else { return }
    let ended =
      media.durationMilliseconds.map {
        $0 > 0 && position.seconds >= Double($0) / 1_000
      } ?? false
    records[key]?.position = MediaPlaybackPosition(
      seconds: ended ? 0 : position.seconds, paused: position.paused)
  }
  fileprivate func accepts(_ context: MediaPlaybackContext, owner: AccountRef) -> Bool {
    active && self.owner == owner && generation == context.generation && context.scope === self
  }
}

nonisolated struct MediaPlaybackContext: Equatable, Sendable {
  weak var scope: MediaPlaybackResumeScope?
  let generation: UUID
  let placement: MediaPlaybackPlacement
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.scope === rhs.scope && lhs.generation == rhs.generation && lhs.placement == rhs.placement
  }
  @MainActor func accepts(_ owner: AccountRef) -> Bool {
    scope?.accepts(self, owner: owner) == true
  }
  @MainActor func position(media: Media, owner: AccountRef) -> MediaPlaybackPosition? {
    scope?.position(self, media: media, owner: owner)
  }
  @MainActor func save(_ position: MediaPlaybackPosition, media: Media, owner: AccountRef) {
    scope?.save(position, context: self, media: media, owner: owner)
  }
}

extension EnvironmentValues {
  @Entry var mediaPlaybackResumeScope: MediaPlaybackResumeScope? = nil
}
