import Foundation
public import RoostDomain
public import RoostIdentity
import RoostPlatform

/// Re-evaluates the latest normalized restriction at the execution boundary, after every await.
/// UI snapshots and a one-view Show never authorize files or Photos transactions.
public nonisolated struct MediaAccessValidator: Sendable {
  let store: TimelineStore
  let settings: @Sendable (AccountRef) async -> SensitiveMediaSettings?
  let validateOwner: @Sendable (AccountRef) async throws -> Void
  let readVisibility: (@Sendable (PostIdentity, AccountRef) async throws -> Void)?
  public init(
    store: TimelineStore,
    settings: @escaping @Sendable (AccountRef) async -> SensitiveMediaSettings?,
    validateOwner: @escaping @Sendable (AccountRef) async throws -> Void,
    readVisibility: (@Sendable (PostIdentity, AccountRef) async throws -> Void)? = nil
  ) {
    self.store = store
    self.settings = settings
    self.validateOwner = validateOwner
    self.readVisibility = readVisibility
  }
  public func access(post: PostIdentity, owner: AccountRef) async throws -> MediaAccess {
    try await access(appearance: PostAppearance(post: post), owner: owner)
  }
  /// Passive execution eligibility. Unknown is not permission; only an explicit execution
  /// starts a focal read. The reading observer below keeps unknown ordinary posts visible.
  public func access(appearance: PostAppearance, owner: AccountRef) async throws -> MediaAccess {
    let (latest, preferences) = try await resolution(
      appearance: appearance, owner: owner, use: .download, resolveUnknown: false)
    return latest.mediaAccess(settings: preferences)
  }
  private func resolution(
    appearance: PostAppearance, owner: AccountRef, use: PostRestrictionUse = .reading,
    resolveUnknown: Bool = true
  ) async throws
    -> (EffectivePostRestrictions, SensitiveMediaSettings?)
  {
    try await validateOwner(owner)
    if use != .reading, resolveUnknown {
      try await resolveVisibility(appearance: appearance, owner: owner)
    }
    // One consistent pair: the restrictions are read once, between two equal settings reads,
    // and the store checks the session itself, so a change of either ends this attempt.
    let preferences = await settings(owner)
    try await validateOwner(owner)
    let latest = try await store.effectiveRestrictions(
      appearance: appearance, owner: owner, use: use)
    guard await settings(owner) == preferences else { throw PostManagementError.unavailable }
    return (latest, preferences)
  }
  private func resolveVisibility(appearance: PostAppearance, owner: AccountRef) async throws {
    let before = try await store.effectiveRestrictions(appearance: appearance, owner: owner)
    guard before.available, !before.unknownVisibility.isEmpty else { return }
    guard let readVisibility else { throw PostVisibilityReadError.unknown }
    // Each unknown identity gets one new focal read, in sequence. A failed or still-unknown
    // answer ends this attempt; only a user retry can start another one.
    for post in before.unknownVisibility {
      do {
        try Task.checkCancellation()
        try await validateOwner(owner)
        try await readVisibility(post, owner)
        try Task.checkCancellation()
        try await validateOwner(owner)
      } catch is OwnershipError { throw OwnershipError.superseded } catch is CancellationError {
        throw CancellationError()
      } catch { throw PostVisibilityReadError.readFailed }
      let latest = try await store.effectiveRestrictions(appearance: appearance, owner: owner)
      guard latest.available else { throw PostVisibilityReadError.restricted }
      guard !latest.unknownVisibility.contains(post) else { throw PostVisibilityReadError.unknown }
    }
    let latest = try await store.effectiveRestrictions(appearance: appearance, owner: owner)
    guard latest.unknownVisibility.isEmpty else { throw PostVisibilityReadError.unknown }
  }
  public func download(_ media: Media, post: PostIdentity?, owner: AccountRef) async throws {
    try await download(media, appearance: post.map { PostAppearance(post: $0) }, owner: owner)
  }
  public func download(_ media: Media, appearance: PostAppearance?, owner: AccountRef) async throws
  {
    guard let appearance else { throw PostManagementError.unavailable }
    let (latest, preferences) = try await resolution(
      appearance: appearance, owner: owner, use: .download)
    let access = latest.mediaAccess(settings: preferences)
    let members =
      (latest.content?.post.media ?? []) + (latest.content?.post.articlePreview?.body?.media ?? [])
    guard let current = members.first(where: { $0.id == media.id }),
      access.canExport, access.canView(current)
    else { throw PostManagementError.unavailable }
  }
  public func resolveDownloadPermission(_ media: Media, post: PostIdentity?, owner: AccountRef)
    async throws
  {
    try await resolveDownloadPermission(
      media, appearance: post.map { PostAppearance(post: $0) }, owner: owner)
  }
  public func resolveDownloadPermission(
    _ media: Media, appearance: PostAppearance?, owner: AccountRef
  )
    async throws
  {
    guard let appearance else { throw PostManagementError.unavailable }
    // Retained for callers of the previous API. No download-permission read is performed.
    try await download(media, appearance: appearance, owner: owner)
  }
  public func imageSource(_ post: PostIdentity, owner: AccountRef, includesMedia: Bool) async throws
  {
    try await imageSource(PostAppearance(post: post), owner: owner, includesMedia: includesMedia)
  }
  public func imageSource(_ appearance: PostAppearance, owner: AccountRef, includesMedia: Bool)
    async throws
  {
    let (latest, preferences) = try await resolution(
      appearance: appearance, owner: owner, use: .export)
    let access = latest.mediaAccess(settings: preferences)
    guard access.available, !includesMedia || access.canExport else {
      throw PostManagementError.unavailable
    }
  }
  /// An entity-only binding: no network request and no invented cursor. The ordinary store's
  /// snapshot stream carries later deletions and restriction changes to an already open sheet.
  public func observe(_ post: PostIdentity, owner: AccountRef) async throws -> AsyncStream<
    MediaAccess
  > {
    try await observe(PostAppearance(post: post), owner: owner)
  }
  public func observe(_ appearance: PostAppearance, owner: AccountRef) async throws -> AsyncStream<
    MediaAccess
  > {
    let root = appearance.ancestors.first ?? appearance.post
    let binding = try await store.bind(
      slotID: UUID(),
      query: QueryIdentity(
        account: owner.id,
        timeline: .post, owner: root.postID), account: owner)
    do {
      _ = try await store.seedEntityPage(binding)
      let snapshots = try await store.snapshots(binding)
      return AsyncStream { continuation in
        let task = Task {
          for await _ in snapshots {
            guard !Task.isCancelled else { break }
            do {
              let (latest, preferences) = try await resolution(appearance: appearance, owner: owner)
              continuation.yield(latest.mediaAccess(settings: preferences))
            } catch is OwnershipError {
              continuation.yield(MediaAccess(warning: nil, isRevealed: false, available: false))
            } catch {
              // A settings change during the read confirms no restriction; the next snapshot
              // answers again, and an open sheet keeps its last answer meanwhile.
            }
          }
          await store.unbind(binding)
          continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
      }
    } catch {
      await store.unbind(binding)
      throw error
    }
  }
}
