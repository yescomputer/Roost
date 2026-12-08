public import CoreGraphics
public import Foundation
public import Observation
import RoostApplication
import RoostDomain
public import RoostIdentity
public import RoostMedia
import SwiftUI

/// Bounded account-scoped Frame-0 preheat cache for post detail navigation.
/// Retains up to `capacity` focal post snapshots for `ttl` seconds and warms the author avatar
/// and primary media or card image so pushing a post detail renders content on Frame 0.
@MainActor @Observable
public final class PostDetailPreheatCoordinator {
  private struct Key: Hashable {
    let owner: AccountRef
    let post: PostIdentity
  }

  private struct Entry {
    let row: PostRowModel
    let expiresAt: Date
    let order: UInt64
  }

  private let capacity: Int
  private let ttl: TimeInterval
  @ObservationIgnored private let now: @Sendable () -> Date
  private var entries: [Key: Entry] = [:]
  public private(set) var invalidationRevision: UInt64 = 0
  @ObservationIgnored private var sequence: UInt64 = 0
  @ObservationIgnored private var warmTasks: [Key: Task<Void, Never>] = [:]

  public init(
    capacity: Int = 32,
    ttl: TimeInterval = 60,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.capacity = max(1, capacity)
    self.ttl = max(1, ttl)
    self.now = now
  }

  public func preheat(
    _ post: PostRowModel,
    images: any ImageLoading,
    environment: MediaEnvironment,
    preference: ImageQualityPreference = .auto,
    mediaAllowed: Bool = true,
    availableWidth: CGFloat = 390,
    scale: CGFloat = 2
  ) {
    guard post.available, !post.readOnlyHistory, let postID = post.id else { return }
    let currentNow = now()
    pruneExpired(at: currentNow)
    sequence &+= 1
    let key = Key(owner: post.owner, post: postID)
    entries[key] = Entry(
      row: post, expiresAt: currentNow.addingTimeInterval(ttl), order: sequence)
    if entries.count > capacity {
      let overflow = entries.count - capacity
      let oldest = entries.sorted { $0.value.order < $1.value.order }.prefix(overflow)
      for (evicted, _) in oldest {
        entries.removeValue(forKey: evicted)
        warmTasks[evicted]?.cancel()
        warmTasks.removeValue(forKey: evicted)
      }
    }

    var requests: [ImageRequest] = []
    let effectiveScale = max(1, scale)
    if let avatarURL = post.author?.avatar,
      let resource = try? ImageVariantResolver.resolve(avatarURL)
    {
      requests.append(
        ImageRequest(
          resource: resource, access: .account(post.owner), environment: environment,
          maximumDimension: max(1, Int(ReadingStyle.avatar * effectiveScale))))
    }
    if mediaAllowed, let primary = post.media.first?.previewURL,
      let resource = try? ImageVariantResolver.resolve(primary)
    {
      requests.append(
        ImageRequest(
          resource: resource, access: .account(post.owner), preference: preference,
          environment: environment,
          maximumDimension: ImageRequest.displayDimension(max(1, availableWidth) * effectiveScale)))
    } else if let cardImage = post.card?.image?.url,
      let resource = try? ImageVariantResolver.resolve(cardImage)
    {
      requests.append(
        ImageRequest(
          resource: resource, access: .account(post.owner), preference: preference,
          environment: environment,
          maximumDimension: ImageRequest.displayDimension(
            max(1, availableWidth) * effectiveScale, limit: 2048)))
    }

    warmTasks[key]?.cancel()
    guard !requests.isEmpty else {
      warmTasks.removeValue(forKey: key)
      return
    }
    warmTasks[key] = Task {
      for request in requests {
        guard !Task.isCancelled else { return }
        _ = try? await images.load(request)
      }
    }
  }

  /// Pure read safe to call from `View.body`; never mutates observed storage.
  public func snapshot(for post: PostIdentity, owner: AccountRef) -> PostRowModel? {
    let key = Key(owner: owner, post: post)
    guard let entry = entries[key], entry.expiresAt > now() else { return nil }
    return entry.row
  }

  public func retain(_ owners: Set<AccountRef>) {
    var removed = false
    for key in Array(entries.keys) where !owners.contains(key.owner) {
      entries.removeValue(forKey: key)
      warmTasks[key]?.cancel()
      warmTasks.removeValue(forKey: key)
      removed = true
    }
    if removed { invalidationRevision &+= 1 }
  }

  public func invalidate(post: PostIdentity, owner: AccountRef) {
    let key = Key(owner: owner, post: post)
    let hadEntry = entries.removeValue(forKey: key) != nil
    let task = warmTasks.removeValue(forKey: key)
    task?.cancel()
    if hadEntry || task != nil { invalidationRevision &+= 1 }
  }

  public func clear() {
    for task in warmTasks.values { task.cancel() }
    warmTasks.removeAll()
    entries.removeAll()
    invalidationRevision &+= 1
  }

  private func pruneExpired(at currentNow: Date) {
    for (key, entry) in entries where entry.expiresAt <= currentNow {
      entries.removeValue(forKey: key)
      warmTasks[key]?.cancel()
      warmTasks.removeValue(forKey: key)
    }
  }
}

/// Pure display decision for a post detail page before authoritative thread rows commit.
/// Preserves the preheated focal post across recoverable network failures for the same account
/// and session, while deferring to authoritative deletions, access restrictions, session
/// invalidations, and fresh empty responses.
enum PostDetailPreheatDisplay: Equatable, Sendable {
  case none
  case loading(PostRowModel)
  case recoverableFailure(PostRowModel, TimelineFailure)
  case idle(PostRowModel)

  var post: PostRowModel? {
    switch self {
    case .none: nil
    case .loading(let post), .recoverableFailure(let post, _), .idle(let post): post
    }
  }

  static func isRecoverableFailure(_ failure: TimelineFailure) -> Bool {
    switch failure {
    case .transport, .offline, .localThrottle, .rateLimited, .decoding, .verification: true
    case .unavailable, .accountAccess, .cancelled, .superseded: false
    }
  }

  static func isAuthoritativeDetailFailure(_ failure: TimelineFailure?) -> Bool {
    switch failure {
    case .accountAccess, .unavailable, .superseded: true
    default: false
    }
  }

  static func shouldSuppressEntityOnlyRows(
    isPostDetail: Bool, cacheState: TimelineCacheState, pagePhase: TimelinePagePhase,
    refreshFailure: TimelineFailure?
  ) -> Bool {
    isPostDetail && cacheState == .entityOnly
      && (pagePhase == .failed || isAuthoritativeDetailFailure(refreshFailure))
  }

  static func resolve(
    isPostDetail: Bool, focalPostID: String?, account: AccountRef, hasRows: Bool,
    detailDeletedByYou: Bool, pagePhase: TimelinePagePhase, cacheState: TimelineCacheState,
    isRefreshing: Bool, refreshFailure: TimelineFailure?, hasFreshRefresh: Bool,
    preheated: PostRowModel?
  ) -> Self {
    guard isPostDetail, !hasRows, !detailDeletedByYou, let focalPostID, let preheated,
      preheated.available, !preheated.readOnlyHistory,
      preheated.owner == account, preheated.id?.postID == focalPostID,
      pagePhase != .failed
    else { return .none }
    if let refreshFailure {
      return isRecoverableFailure(refreshFailure)
        ? .recoverableFailure(preheated, refreshFailure)
        : .none
    }
    if pagePhase == .opening || isRefreshing { return .loading(preheated) }
    if hasFreshRefresh || cacheState == .fresh { return .none }
    return .idle(preheated)
  }
}
