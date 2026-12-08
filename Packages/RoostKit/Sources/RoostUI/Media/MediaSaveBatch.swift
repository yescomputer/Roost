import Foundation
package import Observation
import RoostAppleBridges
import RoostDomain
package import RoostIdentity
import RoostMedia
import RoostPlatform
import SwiftUI

extension EnvironmentValues {
  /// Saves post media to Photos; nil where saving is not offered.
}

@MainActor @Observable final class MediaSaveBatch {
  enum State: Equatable {
    case pending, preparing, submitting, cancelled
    case saved(MediaSaveResult)
    case failed(MediaSaveFailure)
  }
  private(set) var owner: AccountRef
  let post: PostIdentity?
  let appearance: PostAppearance?
  private(set) var states: [MediaIdentity: State]
  private(set) var running = false
  private(set) var cancelling = false
  private(set) var selections: [MediaIdentity: MediaDownloadSelection] = [:]
  @ObservationIgnored private var savedFiles: [MediaIdentity: [URL: MediaSaveResult]] = [:]
  @ObservationIgnored private var media: [MediaIdentity: Media]
  @ObservationIgnored private var work: Task<Void, Never>?
  init(
    owner: AccountRef, media: [Media], post: PostIdentity? = nil, appearance: PostAppearance? = nil
  ) {
    self.owner = owner
    self.post = post
    self.appearance = appearance ?? post.map { PostAppearance(post: $0) }
    self.media = Dictionary(media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    states = self.media.mapValues { _ in .pending }
  }
  func attach(owner: AccountRef, media: [Media]) {
    if self.owner != owner {
      cancel()
      self.owner = owner
    }
    self.media = Dictionary(media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for item in media where states[item.id] == nil { states[item.id] = .pending }
  }
  var savedCount: Int { states.values.filter { if case .saved = $0 { true } else { false } }.count }
  var failedCount: Int {
    states.values.filter { if case .failed = $0 { true } else { false } }.count
  }
  var hasActivity: Bool {
    running || !selections.isEmpty || !savedFiles.isEmpty
      || states.values.contains { $0 != .pending }
  }
  func select(_ selection: MediaDownloadSelection, for id: MediaIdentity) {
    guard !running, let item = media[id],
      let plan = try? MediaSavePlanner.plan(item, selection: selection).get()
    else { return }
    selections[id] = selection
    states[id] = savedFiles[id]?[plan.url].map(State.saved) ?? .pending
  }
  func save(_ ids: [MediaIdentity], using saver: MediaSaver, failuresOnly: Bool = false) {
    guard !running else { return }
    var seen = Set<MediaIdentity>()
    let items = ids.compactMap { id -> Media? in
      guard seen.insert(id).inserted else { return nil }
      if failuresOnly {
        guard case .failed = states[id] else { return nil }
      } else {
        guard let state = states[id] else { return nil }
        if case .saved = state { return nil }
        if state == .preparing || state == .submitting { return nil }
      }
      return media[id]
    }
    guard !items.isEmpty else { return }
    running = true
    cancelling = false
    let captured = owner
    let choices = selections
    work = Task { [self] in
      for item in items {
        guard !Task.isCancelled, owner == captured else {
          if states[item.id] == .pending { states[item.id] = .cancelled }
          continue
        }
        states[item.id] = .preparing
        do {
          let choice = choices[item.id] ?? .best
          let plan = try? MediaSavePlanner.plan(item, selection: choice).get()
          let result = try await saver.save(
            item, owner: captured, post: post, appearance: appearance, selection: choice
          ) {
            [weak self] stage in
            await self?.stage(stage, id: item.id)
          }
          // Photos may have completed after cancellation/account switching. Its explicit
          // success belongs to this account's batch and must never become retryable.
          states[item.id] = .saved(result)
          if let plan { savedFiles[item.id, default: [:]][plan.url] = result }
        } catch {
          if Task.isCancelled || error is CancellationError || error is OwnershipError {
            states[item.id] = .cancelled
          } else {
            states[item.id] = .failed((error as? MediaSaveFailure) ?? .saveFailed)
          }
        }
      }
      running = false
      cancelling = false
      work = nil
    }
  }
  func cancel() {
    guard running else { return }
    cancelling = true
    work?.cancel()
  }
  private func stage(_ stage: MediaSaveStage, id: MediaIdentity) {
    states[id] = stage == .submitting ? .submitting : .preparing
  }
}

/// Results outlive a gallery sheet, remain private to their account and stop on owner change.
@MainActor @Observable package final class MediaOperations {
  static let defaultMaximumRetainedBatches = 64
  private struct Key: Hashable {
    let account: AccountID
    let post: PostIdentity?
    let appearance: PostAppearance?
    let media: Set<MediaIdentity>
  }
  let owner: AccountRef?
  private(set) var isInvalidated = false
  @ObservationIgnored private let maximumRetainedBatches: Int
  @ObservationIgnored private var batches: [Key: MediaSaveBatch] = [:]
  @ObservationIgnored private var order: [Key] = []
  package init(
    owner: AccountRef? = nil, maximumRetainedBatches: Int = defaultMaximumRetainedBatches
  ) {
    self.owner = owner
    self.maximumRetainedBatches = max(1, maximumRetainedBatches)
  }
  var retainedBatchCount: Int { batches.count }
  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    for batch in batches.values { batch.cancel() }
    batches.removeAll()
    order.removeAll()
  }
  func batch(
    owner: AccountRef, post: PostIdentity?, media: [Media], appearance: PostAppearance? = nil
  ) -> MediaSaveBatch {
    // A refreshed post can add/remove media. Its unchanged successful identities stay
    // saved; only galleries without a post need the collection itself as their scope.
    let key = Key(
      account: owner.id, post: post, appearance: appearance,
      media: post == nil ? Set(media.map(\.id)) : [])
    if let existing = batches[key] {
      touch(key)
      existing.attach(owner: owner, media: media)
      return existing
    }
    let value = MediaSaveBatch(owner: owner, media: media, post: post, appearance: appearance)
    batches[key] = value
    touch(key)
    evictOverflowIfNeeded(preserving: key)
    return value
  }
  func releaseIfIdle(_ batch: MediaSaveBatch) {
    guard !batch.hasActivity,
      let key = batches.first(where: { $0.value === batch })?.key
    else { return }
    batches.removeValue(forKey: key)
    order.removeAll { $0 == key }
  }
  private func touch(_ key: Key) {
    order.removeAll { $0 == key }
    order.append(key)
  }
  private func evictOverflowIfNeeded(preserving current: Key) {
    while batches.count > maximumRetainedBatches {
      guard
        let index = order.firstIndex(where: { key in
          key != current && batches[key]?.running != true
        })
      else { break }
      let evicted = order.remove(at: index)
      batches.removeValue(forKey: evicted)
    }
  }
}
