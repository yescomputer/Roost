#if DEBUG
  import RoostPlatform
  import Foundation
  public import RoostDomain
  public import RoostIdentity
  import RoostProtocol
  public import RoostPersistence

  public nonisolated struct SyntheticOwnProfileEditor: OwnProfileEditing {
    private let store: TimelineStore
    private let journal: ProfileEditJournal
    private let writes: SyntheticWrites
    private let cache: TimelineFileCache
    public let imagesAvailable: Bool
    public var bannerAvailable: Bool { imagesAvailable }
    public init(
      store: TimelineStore, journal: ProfileEditJournal, writes: SyntheticWrites,
      cache: TimelineFileCache, imageSelection: Bool = false
    ) {
      self.store = store
      self.journal = journal
      self.writes = writes
      self.cache = cache
      // Only local selection is enabled in this scenario; remote image saves remain unavailable.
      imagesAvailable = imageSelection
    }
    public func pending(owner: AccountRef) async throws -> ProfileEditReceipt? {
      try await journal.receipt(owner: owner)
    }
    public func read(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot {
      guard
        let user = [SyntheticTimelines.account, SyntheticTimelines.secondAccount].first(where: {
          $0.id == owner.id.userID && $0.username == username
        })
      else { throw ProfileEditingError.unavailable }
      let fields =
        writes.profile(account: owner.id)
        ?? OwnProfileFields(
          name: user.name,
          bio: user.bio, location: "上海 · Oslo", website: "https://example.invalid/roost")
      var patch = UserPatch(id: UserIdentity(userID: user.id), fetchedAt: Date())
      patch.name = .value(fields.name)
      patch.username = .value(username)
      patch.bio = .value(fields.bio)
      patch.location = .value(fields.location)
      patch.website = fields.website.isEmpty ? .null : .value(URL(string: fields.website)!)
      patch.visibility = .value(.visible)
      _ = try await store.applyOwnProfile(patch, account: owner)
      return OwnProfileSnapshot(
        owner: owner, username: username, fields: fields,
        birthdate: ProfileBirthdate(
          day: 1, month: 1, year: 1990,
          visibility: "self", yearVisibility: "self"), avatar: "", banner: "", patch: patch)
    }
    public func save(_ fields: OwnProfileFields, baseline: OwnProfileSnapshot) async throws
      -> ProfileEditResult
    {
      guard ProfileEditValidation.valid(fields) else { throw ProfileEditingError.invalidFields }
      let fresh = try await read(username: baseline.username, owner: baseline.owner)
      guard fresh.matchesBaseline(baseline) else { throw ProfileEditingError.changed }
      let receipt = try await journal.claim(fields, operation: UUID(), owner: baseline.owner)
      writes.changeProfile(fields, account: baseline.owner.id)
      let after = try await read(username: baseline.username, owner: baseline.owner)
      let value = try await store.applyOwnProfile(after.patch, account: baseline.owner)
      var cacheSaved = true
      do { try await cache.saveOwnProfile(value, owner: baseline.owner) } catch {
        cacheSaved = false
      }
      try await journal.finish(operation: receipt.operation, owner: baseline.owner)
      return ProfileEditResult(snapshot: after, cacheSaved: cacheSaved)
    }
    public func useCurrent(username: String, owner: AccountRef) async throws -> OwnProfileSnapshot {
      let receipt = try await pending(owner: owner)
      let fresh = try await read(username: username, owner: owner)
      if let receipt { try await journal.finish(operation: receipt.operation, owner: owner) }
      return fresh
    }
  }
#endif
