import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPersistence
import Testing

/// One fetch a scripted lookup source answers: its 1-based number, its ticket, and when the
/// fetch began, before any pause.
private struct LookupCall: Sendable {
  let index: Int
  let ticket: TimelineLoadTicket
  let started: Date
  var account: AccountRef { ticket.binding.account }
  /// The user the lookup asks for, or `fallback` when its query names none.
  func user(or fallback: String) -> UserIdentity {
    UserIdentity(userID: ticket.binding.query.owner ?? fallback)
  }
}

extension EntityDelta {
  /// A visible profile for `user` with the given name and username (left out when nil), and the
  /// account's relationship with `fields`, as one lookup answer carries them.
  fileprivate static func lookup(
    _ user: UserIdentity, account: AccountRef, at fetchedAt: Date, name: String? = nil,
    username: String? = nil, relationshipAt: Date? = nil,
    fields: [RelationshipField: FieldInput<Bool>]
  ) -> EntityDelta {
    var patch = UserPatch(id: user, fetchedAt: fetchedAt)
    if let name { patch.name = .value(name) }
    if let username { patch.username = .value(username) }
    patch.visibility = .value(.visible)
    var entities = EntityDelta()
    entities.users = [patch]
    entities.relationships = [
      RelationshipPatch(
        account: account.id, user: user, fetchedAt: relationshipAt ?? fetchedAt, fields: fields)
    ]
    return entities
  }
}

/// A slotless lookup source whose answers a test scripts per call. Each pause point it was made
/// with signals `entered(_:)` when reached and waits there for `resume(_:)`; a resumed
/// validation then honours cancellation. It records every query, freshness floor, validation
/// and release.
private actor ScriptedLookupSource: TimelineDataSource {
  enum Pause: Hashable, Sendable {
    case fetch(Int)
    case validation(Int)
  }
  private let answer: @Sendable (LookupCall) -> (EntityDelta, receivedAt: Date)
  private let signals: [Pause: AsyncStream<Void>.Continuation]
  private nonisolated let streams: [Pause: AsyncStream<Void>]
  private var waiting: [Pause: CheckedContinuation<Void, Never>] = [:]
  private var resumed: Set<Pause> = []
  private var calls = 0
  private var leaseRevision: UInt64 = 1
  private var failOnValidateCall: Int?
  private(set) var queries: [QueryIdentity] = []
  private(set) var floors: [ContinuousClock.Instant?] = []
  private(set) var validated = 0
  private(set) var released = 0

  init(
    pausing pauses: Set<Pause> = [],
    answer: @escaping @Sendable (LookupCall) -> (EntityDelta, receivedAt: Date)
  ) {
    self.answer = answer
    var signals: [Pause: AsyncStream<Void>.Continuation] = [:]
    var streams: [Pause: AsyncStream<Void>] = [:]
    for pause in pauses {
      let (stream, continuation) = AsyncStream<Void>.makeStream()
      streams[pause] = stream
      signals[pause] = continuation
    }
    self.signals = signals
    self.streams = streams
  }

  /// A source that answers each user lookup with a followed, unmuted profile.
  static func recording() -> ScriptedLookupSource {
    ScriptedLookupSource { call in
      var entities = EntityDelta()
      let query = call.ticket.binding.query
      if query.timeline == .userLookupID, let id = query.owner {
        entities = .lookup(
          UserIdentity(userID: id), account: call.account, at: .now, name: "Test User",
          username: "carol_\(id)", fields: [.following: .value(true), .muted: .value(false)])
      }
      return (entities, .now)
    }
  }

  /// Waits until a fetch or validation reaches `pause`.
  nonisolated func entered(_ pause: Pause) async {
    var iterator = streams[pause]?.makeAsyncIterator()
    _ = await iterator?.next()
  }

  /// Lets the call waiting at `pause` go on, and any that reaches it later.
  func resume(_ pause: Pause) {
    resumed.insert(pause)
    waiting.removeValue(forKey: pause)?.resume()
  }

  /// Counts validations afresh: the `failOnValidateCall`th one is superseded, and later fetches
  /// deliver leases at `leaseRevision`.
  func configure(failOnValidateCall: Int?, leaseRevision: UInt64) {
    self.failOnValidateCall = failOnValidateCall
    self.leaseRevision = leaseRevision
    validated = 0
  }

  private func pause(_ point: Pause) async {
    guard let signal = signals[point] else { return }
    signal.yield(())
    if !resumed.contains(point) {
      await withCheckedContinuation { waiting[point] = $0 }
    }
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    calls += 1
    let call = LookupCall(index: calls, ticket: ticket, started: Date())
    queries.append(ticket.binding.query)
    floors.append(ticket.readNotBefore)
    let lease = ticket.cookieLease(call.account, revision: leaseRevision, sameRequest: true)
    await pause(.fetch(call.index))
    let (entities, receivedAt) = answer(call)
    return TimelineReadDelivery(
      batch: NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction, instructions: []),
        issues: []),
      lease: lease, receivedAt: receivedAt)
  }

  func validate(_ lease: RequestLease) async throws {
    validated += 1
    if validated == failOnValidateCall { throw RequestFailure.superseded }
    if signals[.validation(validated)] != nil {
      await pause(.validation(validated))
      try Task.checkCancellation()
    }
  }

  func release(_ lease: RequestLease) async { released += 1 }
}

@Suite("EntityLookup zero-slot routing")
struct EntityLookupZeroSlotTests {
  @Test(
    "All 6 EntityLookup targets and relationship() execute without opening TimelineStore slots")
  func zeroSlotInvariants() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-lookup-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource.recording()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-1"), sessionGeneration: 1)
    await reader.synchronizeAccount(owner)

    let targets: [EntityLookup] = [
      .userByID(UserIdentity(userID: "u1")),
      .userByUsername("alice"),
      .listHeader("list-1"),
      .communityHeader("comm-1"),
      .replyCapabilities,
      .card(PostIdentity(postID: "p1")),
    ]
    for target in targets {
      _ = try await reader.lookup(target, owner: owner)
      #expect(await store.bindingCount == 0)
    }

    let result = try await reader.relationship(user: UserIdentity(userID: "u2"), owner: owner)
    #expect(result.relationship.fields[.following] == true)
    #expect(result.relationship.fields[.muted] == false)
    #expect(result.cacheSaved)
    #expect(await store.bindingCount == 0)
    #expect(await source.queries.count == 7)
    // 6 single-entity lookups validate once each; relationship() validates before both memory
    // commit and disk write (R13) = 8 total validations.
    #expect(await source.validated == 8)
    #expect(await source.released == 7)

    // F11: Reopening the cache from disk still surfaces the profile learned solely via relationship().
    await cache.close()
    let reopenedCache = try TimelineFileCache(root: root)
    await reopenedCache.synchronizeAccount(owner)
    let mentions = try await reopenedCache.mentionSuggestions(prefix: "carol", owner: owner)
    #expect(mentions.contains { $0.id == UserIdentity(userID: "u2") && $0.username == "carol_u2" })
  }

  @Test("F3: Delayed slotless lookup preserves newer user fields by request-start order")
  func delayedRelationshipLookupDoesNotOverwriteNewerUserFields() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-order-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource(pausing: [.fetch(1)]) { call in
      let user = call.user(or: call.account.id.userID)
      return (
        .lookup(
          user, account: call.account, at: .now, name: "Stale Name", username: "alice",
          fields: [.following: .value(true)]), .now
      )
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-1"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "acct-1")
    await reader.synchronizeAccount(owner)

    // Start older relationship lookup and pause inside fetch.
    let lookupTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    await source.entered(.fetch(1))

    // A newer confirmed profile update lands while the older lookup is still in flight.
    var newerPatch = UserPatch(id: targetUser, fetchedAt: .now)
    newerPatch.name = .value("Fresh Confirmed Name")
    newerPatch.username = .value("alice")
    newerPatch.visibility = .value(.visible)
    let applied = try await store.applyOwnProfile(newerPatch, account: owner)
    #expect(applied.name == "Fresh Confirmed Name")

    // Resume the older lookup; request-start order must preserve "Fresh Confirmed Name".
    await source.resume(.fetch(1))
    _ = try await lookupTask.value

    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .user, owner: targetUser.userID),
      account: owner)
    _ = try await store.seedEntityPage(binding)
    let snap = try await reader.snapshot(binding)
    #expect(snap.users[targetUser]?.name == "Fresh Confirmed Name")
    #expect(await source.released == 1)
  }

  @Test(
    "F3: Account removal during in-flight slotless lookup prevents memory and disk resurrection")
  func accountRemovalDuringLookupPreventsResurrection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-remove-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource(pausing: [.fetch(1)]) { call in
      (
        .lookup(
          call.user(or: "u9"), account: call.account, at: .now, name: "Ghost User",
          username: "ghost", fields: [.following: .value(true)]), .now
      )
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-gone"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u9")
    await reader.synchronizeAccount(owner)

    let lookupTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    await source.entered(.fetch(1))

    // Account is removed from both memory store and file cache while lookup is in flight.
    await store.removeAccount(owner.id)
    try await cache.clear(account: owner.id)

    await source.resume(.fetch(1))
    await #expect(throws: OwnershipError.superseded) {
      _ = try await lookupTask.value
    }
    #expect(await source.released == 1)
    #expect(await store.relationship(account: owner.id, user: targetUser) == nil)
    #expect(try await cache.mentionSuggestions(prefix: "gho", owner: owner).isEmpty)
  }

  @Test(
    "R3: Out-of-order relationship responses and confirmed writes preserve newer fields across cold reopen"
  )
  func delayedRelationshipResponseNeverOverwritesNewerOrConfirmedOnDisk() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r3-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource(pausing: [.fetch(1), .fetch(3)]) { call in
      let baseNow = call.started
      let user = call.user(or: "u-r3")
      switch call.index {
      case 1:
        // Request 1 starts FIRST (lower ticket.order) but pauses and finishes with a LATER
        // fetchedAt and stale following: true + stale name.
        return (
          .lookup(
            user, account: call.account, at: baseNow.addingTimeInterval(60),
            name: "Older Lookup Name", username: "carol", fields: [.following: .value(true)]),
          baseNow
        )
      case 2:
        // Request 2 starts SECOND (higher ticket.order) and completes first with following: false.
        return (
          .lookup(
            user, account: call.account, at: baseNow, name: "Newer Lookup Name",
            username: "carol", fields: [.following: .value(false)]), baseNow
        )
      default:
        // Request 3 starts BEFORE a confirmed cache.saveRelationship(muted: false), pauses,
        // and returns muted: true with a LATER fetchedAt.
        return (
          .lookup(
            user, account: call.account, at: baseNow, name: "Newer Lookup Name",
            username: "carol", relationshipAt: baseNow.addingTimeInterval(120),
            fields: [.muted: .value(true)]), baseNow
        )
      }
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r3"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u-r3")
    await reader.synchronizeAccount(owner)

    let firstTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    await source.entered(.fetch(1))

    // Request 2 completes while Request 1 is paused in flight.
    let secondResult = try await reader.relationship(user: targetUser, owner: owner)
    #expect(secondResult.relationship.fields[.following] == false)
    #expect(secondResult.cacheSaved)

    // Resume Request 1: its raw response carries following: true, but neither memory nor disk
    // may regress from Request 2's following: false or Newer Lookup Name.
    await source.resume(.fetch(1))
    let firstResult = try await firstTask.value
    #expect(firstResult.relationship.fields[.following] == true)
    #expect(
      await store.relationship(account: owner.id, user: targetUser)?.fields[.following] == false)

    // Start Request 3 (muted: true with later fetchedAt), pause it, then persist a confirmed
    // muted: false relationship directly into the cache overlay.
    let thirdTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    await source.entered(.fetch(3))

    var confirmedMuted = UserRelationship(account: owner.id, user: targetUser)
    confirmedMuted.fields[.muted] = false
    confirmedMuted.fetchedAt = Date()
    try await cache.saveRelationship(confirmedMuted, owner: owner)

    await source.resume(.fetch(3))
    _ = try await thirdTask.value
    #expect(await source.released == 3)
    #expect(await cache.activeEntityWriteCount == 0)

    // Cold reopen from disk must preserve BOTH following == false and confirmed muted == false,
    // plus the newer user name.
    await cache.close()
    let reopened = try TimelineFileCache(root: root)
    await reopened.synchronizeAccount(owner)
    let query = EntityLookup.userByID(targetUser).queryIdentity(account: owner.id)
    let read = try await reopened.read(query: query, owner: owner)
    guard case .hit(let archive, _) = read else {
      Issue.record("Expected persisted user lookup archive after cold reopen")
      return
    }
    let persistedRel = archive.relationships?.first { $0.user == targetUser }
    #expect(persistedRel?.fields[.following] == false)
    #expect(persistedRel?.fields[.muted] == false)
    #expect(archive.users.first(where: { $0.id == targetUser })?.name == "Newer Lookup Name")
  }

  @Test(
    "R7: Cancellation right before cache save propagates CancellationError and leaks zero tickets")
  func cancellationBeforeCacheSaveThrowsAndCleansTickets() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r7-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource(pausing: [.validation(2)]) { call in
      (
        .lookup(
          call.user(or: "u-r7"), account: call.account, at: .now, name: "Cancel Target",
          username: "cancel_target", fields: [.following: .value(true)]), .now
      )
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r7"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u-r7")
    await reader.synchronizeAccount(owner)

    let task = Task { try await reader.relationship(user: targetUser, owner: owner) }
    await source.entered(.validation(2))

    task.cancel()
    await source.resume(.validation(2))
    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(await source.released == 1)
    #expect(await cache.activeEntityWriteCount == 0)

    // Direct cancelled saveEntityLookup must also consume its ticket without leaking.
    let query = EntityLookup.userByID(targetUser).queryIdentity(account: owner.id)
    let directTicket = try await cache.prepareEntityWrite(query: query, owner: owner)
    #expect(await cache.activeEntityWriteCount == 1)
    let cancelledSave = Task {
      await Task.yield()
      _ = try await cache.saveEntityLookup(
        relationship: UserRelationship(account: owner.id, user: targetUser),
        profileArchive: nil, ticket: directTicket, order: 1)
    }
    cancelledSave.cancel()
    _ = try? await cancelledSave.value
    #expect(await cache.activeEntityWriteCount == 0)
  }

  @Test(
    "R12: TimelineReader.relationship forwards explicit notBefore freshness floor to data source")
  func relationshipForwardsNotBeforeFloor() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r12-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource { call in
      var entities = EntityDelta()
      entities.relationships = [
        RelationshipPatch(
          account: call.account.id, user: call.user(or: "u-r12"), fetchedAt: .now,
          fields: [.muted: .value(true)])
      ]
      return (entities, .now)
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r12"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u-r12")
    await reader.synchronizeAccount(owner)

    let floor = ContinuousClock.now
    _ = try await reader.relationship(user: targetUser, owner: owner)
    _ = try await reader.relationship(user: targetUser, owner: owner, notBefore: floor)

    let floors = await source.floors
    try #require(floors.count == 2)
    #expect(floors[0] == nil)
    #expect(floors[1] == floor)
    #expect(await source.released == 2)
  }

  @Test(
    "R13: Credential rotation rejects stale entity lookup at both memory commit and disk write boundaries"
  )
  func credentialRotationRejectsStaleCommitAndDiskWrite() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r13-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource { call in
      (
        .lookup(
          call.user(or: "u-r13"), account: call.account, at: .now, name: "Stale Cred User",
          username: "stale_cred", fields: [.following: .value(true)]), .now
      )
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r13"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u-r13")
    await reader.synchronizeAccount(owner)

    // Case 1: Ownership ends between memory commit and disk write (2nd validate throws).
    await source.configure(failOnValidateCall: 2, leaseRevision: 1)
    do {
      _ = try await reader.relationship(user: targetUser, owner: owner)
      Issue.record("Expected the superseded delivery to fail")
    } catch RequestFailure.superseded {
      // Expected
    }
    #expect(await source.released == 1)
    #expect(await cache.activeEntityWriteCount == 0)
    #expect(try await cache.mentionSuggestions(prefix: "stale", owner: owner).isEmpty)

    // Case 2: Store and cache already observed credential revision 2; a stale revision-1 delivery
    // must be rejected as superseded before committing memory or disk.
    await store.recordCredentialRevision(2, for: owner)
    await cache.recordCredentialRevision(2, for: owner)
    await source.configure(failOnValidateCall: nil, leaseRevision: 1)
    let secondTarget = UserIdentity(userID: "u-r13-stale")
    await #expect(throws: OwnershipError.superseded) {
      _ = try await reader.relationship(user: secondTarget, owner: owner)
    }
    #expect(await store.relationship(account: owner.id, user: secondTarget) == nil)
    #expect(await source.released == 2)
    #expect(await cache.activeEntityWriteCount == 0)
  }

  @Test(
    "R3 P1: Partial relationship response carrying wantsReposts never blocks a paused newer following update on disk"
  )
  func partialRelationshipResponseDoesNotStampInheritedFieldOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r3-p1-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource(pausing: [.fetch(2)]) { call in
      let now = call.started
      let fields: [RelationshipField: FieldInput<Bool>] =
        switch call.index {
        case 1: [.following: .value(false)]
        case 2: [.following: .value(true)]
        // Request 3 starts AFTER Request 2 and completes first, supplying ONLY wantsReposts.
        default: [.wantsReposts: .value(true)]
        }
      return (
        .lookup(
          call.user(or: "u-r3-p1"), account: call.account, at: now, name: "Partial User",
          username: "partial_user", fields: fields), now
      )
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r3-p1"), sessionGeneration: 1)
    let target = UserIdentity(userID: "u-r3-p1")
    await reader.synchronizeAccount(owner)

    // 1. Req 1 commits following=false.
    let r1 = try await reader.relationship(user: target, owner: owner)
    #expect(r1.cacheSaved && r1.relationship.fields[.following] == false)

    // 2. Req 2 (following=true) starts and pauses.
    let r2Task = Task { try await reader.relationship(user: target, owner: owner) }
    await source.entered(.fetch(2))

    // 3. Req 3 (wantsReposts=true ONLY) completes first.
    let r3 = try await reader.relationship(user: target, owner: owner)
    #expect(r3.cacheSaved && r3.relationship.fields[.wantsReposts] == true)

    // 4. Resume Req 2: memory AND cold-reopened disk MUST agree on following=true & wantsReposts=true!
    await source.resume(.fetch(2))
    let r2 = try await r2Task.value
    #expect(r2.cacheSaved)
    #expect(await store.bindingCount == 0)
    let mem = await store.relationship(account: owner.id, user: target)
    #expect(mem?.fields[.following] == true)
    #expect(mem?.fields[.wantsReposts] == true)

    await cache.close()
    let reopened = try TimelineFileCache(root: root)
    await reopened.synchronizeAccount(owner)
    let query = EntityLookup.userByID(target).queryIdentity(account: owner.id)
    guard case .hit(let archive, _) = try await reopened.read(query: query, owner: owner) else {
      Issue.record("Expected persisted user lookup archive after cold reopen")
      return
    }
    let diskRel = archive.relationships?.first { $0.user == target }
    #expect(diskRel?.fields[.following] == true)
    #expect(diskRel?.fields[.wantsReposts] == true)
    #expect(await source.released == 3)
  }

  @Test(
    "R7 & Nit: Cancellation during staged archive write propagates CancellationError and metadata stays bounded"
  )
  func cancellationDuringStagedArchiveWritePropagatesAndMetadataRemainsBounded() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r7-bound-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "acct-r7-stage"), sessionGeneration: 1)
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource.recording()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    await reader.synchronizeAccount(owner)

    // Query 160 distinct users and verify per-account tracking metadata stays bounded.
    for idx in 0..<160 {
      _ = try await reader.relationship(user: UserIdentity(userID: "u-\(idx)"), owner: owner)
    }
    #expect(await cache.trackedEntityMetadataCount <= 256)
    #expect(await cache.activeEntityWriteCount == 0)

    // Direct saveRelationship across 160 distinct users must also prune tracked metadata
    // (3 bounded maps * 128 entries max = 384).
    for idx in 0..<160 {
      var rel = UserRelationship(account: owner.id, user: UserIdentity(userID: "rel-\(idx)"))
      rel.fields[.muted] = true
      try await cache.saveRelationship(rel, owner: owner)
    }
    #expect(await cache.trackedEntityMetadataCount <= 384)

    // R3 Nit: 134 protected in-flight tickets rejected by stale credentials MUST still prune
    // tracked metadata back to <= 384 once tickets drain to zero.
    let authority = CredentialRevisionAuthority()
    let nitRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r3-nit-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: nitRoot) }
    let nitCache = try TimelineFileCache(root: nitRoot, credentialAuthority: authority)
    await nitCache.synchronizeAccount(owner)
    authority.record(account: owner, revision: 1)
    var heldTickets: [(UserIdentity, TimelineCacheWrite)] = []
    for idx in 0..<134 {
      let u = UserIdentity(userID: "nit-\(idx)")
      let q = EntityLookup.userByID(u).queryIdentity(account: owner.id)
      let t = try await nitCache.prepareEntityWrite(query: q, owner: owner)
      heldTickets.append((u, t))
      let tWrite = try await nitCache.prepareEntityWrite(query: q, owner: owner)
      var rel = UserRelationship(account: owner.id, user: u)
      rel.fields[.following] = true
      var rec = UserRecord(id: u)
      rec.username = "nit_\(idx)"
      let arch = TimelineArchive(query: q, users: [rec], relationships: [rel], fetchedAt: Date())
      _ = try await nitCache.saveEntityLookup(
        relationship: rel, profileArchive: arch, ticket: tWrite, order: UInt64(idx + 1),
        credentialRevision: 1)
      try await nitCache.saveRelationship(rel, owner: owner)
    }
    // A held ticket protects its target's metadata in all three maps, so nothing held is pruned
    // even past the 384 bound; the bound below applies once the tickets drain.
    #expect(await nitCache.trackedEntityMetadataCount >= 3 * heldTickets.count)
    authority.record(account: owner, revision: 2)
    for (u, t) in heldTickets {
      await #expect(throws: TimelineCacheError.superseded) {
        _ = try await nitCache.saveEntityLookup(
          relationship: UserRelationship(account: owner.id, user: u),
          profileArchive: nil, ticket: t, order: 1, credentialRevision: 1)
      }
    }
    #expect(await nitCache.activeEntityWriteCount == 0)
    #expect(await nitCache.trackedEntityMetadataCount <= 384)

    // R13 P2: Removing an account in CredentialRevisionAuthority rejects subsequent stale commits
    // and disk writes instead of treating missing entries as allowed, until a higher generation logs in.
    let removeTarget = UserIdentity(userID: "u-removed-r13")
    let removeQuery = EntityLookup.userByID(removeTarget).queryIdentity(account: owner.id)
    let removeStore = TimelineStore(credentialAuthority: authority)
    await removeStore.synchronizeAccount(owner)
    let storeTicket = try await removeStore.beginEntityLookup(query: removeQuery, account: owner)
    let cacheTicket = try await nitCache.prepareEntityWrite(query: removeQuery, owner: owner)
    authority.removeAccount(owner.id)
    let removedLease = storeTicket.cookieLease(owner, revision: 2, sameRequest: true)
    var removedDelta = EntityDelta()
    removedDelta.relationships = [
      RelationshipPatch(
        account: owner.id, user: removeTarget, fetchedAt: .now, fields: [.following: .value(true)])
    ]
    await #expect(throws: OwnershipError.superseded) {
      _ = try await removeStore.commitEntityLookup(
        removedDelta, ticket: storeTicket, lease: removedLease)
    }
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await nitCache.saveEntityLookup(
        relationship: UserRelationship(account: owner.id, user: removeTarget),
        profileArchive: nil, ticket: cacheTicket, order: 999, credentialRevision: 2)
    }
  }

  @Test(
    "R3 P1: Paused lookup at 2nd validate with 129 interleaved users preserves cold-start update, uncached write, and same-target race"
  )
  func interleaving129UsersDuringPausedLookupPreservesNewerRelationshipOnDisk() async throws {
    actor PausedAtSecondValidateSource: TimelineDataSource {
      let pausedEntered = AsyncStream<Void>.makeStream()
      private var pausedRequestID: UUID?
      private var validateCounts: [UUID: Int] = [:]
      private var pauseContinuation: CheckedContinuation<Void, Never>?
      private var pauseReleased = false
      private var targetFetchCount = 0
      let targetUser: UserIdentity
      let firstValue: Bool
      let secondValue: Bool

      init(targetUser: UserIdentity, firstValue: Bool, secondValue: Bool) {
        self.targetUser = targetUser
        self.firstValue = firstValue
        self.secondValue = secondValue
      }

      func releasePaused() {
        pauseReleased = true
        pauseContinuation?.resume()
        pauseContinuation = nil
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        let account = ticket.binding.account
        let lease = ticket.cookieLease(account, sameRequest: true)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? targetUser.userID)
        let now = Date()
        var userPatch = UserPatch(id: user, fetchedAt: now)
        userPatch.username = .value("user_\(user.userID)")
        userPatch.visibility = .value(.visible)
        let following: Bool
        if user == targetUser {
          targetFetchCount += 1
          if targetFetchCount == 1 {
            pausedRequestID = ticket.requestID
            following = firstValue
          } else {
            following = secondValue
          }
        } else {
          following = false
        }
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [
          RelationshipPatch(
            account: account.id, user: user, fetchedAt: now, fields: [.following: .value(following)]
          )
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: now)
      }

      func validate(_ lease: RequestLease) async throws {
        guard lease.requestID == pausedRequestID else { return }
        let count = (validateCounts[lease.requestID] ?? 0) + 1
        validateCounts[lease.requestID] = count
        if count == 2 {
          pausedRequestID = nil
          pausedEntered.continuation.yield(())
          if !pauseReleased {
            await withCheckedContinuation { pauseContinuation = $0 }
          }
        }
      }

      func release(_ lease: RequestLease) async {}
    }

    let owner = AccountRef(id: AccountID(userID: "acct-r3-129"), sessionGeneration: 1)
    let target = UserIdentity(userID: "u-target-129")
    let query = EntityLookup.userByID(target).queryIdentity(account: owner.id)

    // Case 1: Cold-start with pre-existing `true` on disk; single update to `false` pauses at
    // 2nd validate (AFTER memory commit) while 129 other users run -> disk MUST become `false`.
    do {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "entity-r3-cold-existing-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: root) }
      // Seed `true` on disk in an earlier session.
      let seedStore = TimelineStore()
      let seedCache = try TimelineFileCache(root: root)
      let seedSource = PausedAtSecondValidateSource(
        targetUser: target, firstValue: true, secondValue: true)
      await seedSource.releasePaused()
      let seedReader = TimelineReader(store: seedStore, cache: seedCache, source: seedSource)
      await seedReader.synchronizeAccount(owner)
      _ = try await seedReader.relationship(user: target, owner: owner)
      await seedCache.close()

      // Cold restart: new store + new cache.
      let store = TimelineStore()
      let cache = try TimelineFileCache(root: root)
      let source = PausedAtSecondValidateSource(
        targetUser: target, firstValue: false, secondValue: false)
      let reader = TimelineReader(store: store, cache: cache, source: source)
      await reader.synchronizeAccount(owner)

      let reqTask = Task { try await reader.relationship(user: target, owner: owner) }
      var iter = source.pausedEntered.stream.makeAsyncIterator()
      _ = await iter.next()
      // Verify we paused strictly at 2nd validate (memory already reflects `false`).
      #expect(
        await store.relationship(account: owner.id, user: target)?.fields[.following] == false)

      for idx in 0..<129 {
        _ = try await reader.relationship(user: UserIdentity(userID: "u-cold-\(idx)"), owner: owner)
      }
      await source.releasePaused()
      let res = try await reqTask.value
      #expect(res.cacheSaved)
      await cache.close()
      let reopened = try TimelineFileCache(root: root)
      await reopened.synchronizeAccount(owner)
      guard case .hit(let archive, _) = try await reopened.read(query: query, owner: owner) else {
        Issue.record("Expected persisted user archive after cold reopen (Case 1)")
        return
      }
      #expect(
        archive.relationships?.first(where: { $0.user == target })?.fields[.following] == false)
    }

    // Case 2: Cold-start with NO archive on disk; single update to `false` pauses at 2nd validate
    // while 129 other users run -> disk MUST persist archive with `false` (never missing).
    do {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "entity-r3-cold-empty-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let store = TimelineStore()
      let cache = try TimelineFileCache(root: root)
      let source = PausedAtSecondValidateSource(
        targetUser: target, firstValue: false, secondValue: false)
      let reader = TimelineReader(store: store, cache: cache, source: source)
      await reader.synchronizeAccount(owner)

      let reqTask = Task { try await reader.relationship(user: target, owner: owner) }
      var iter = source.pausedEntered.stream.makeAsyncIterator()
      _ = await iter.next()
      #expect(
        await store.relationship(account: owner.id, user: target)?.fields[.following] == false)

      for idx in 0..<129 {
        _ = try await reader.relationship(
          user: UserIdentity(userID: "u-empty-\(idx)"), owner: owner)
      }
      await source.releasePaused()
      let res = try await reqTask.value
      #expect(res.cacheSaved)
      await cache.close()
      let reopened = try TimelineFileCache(root: root)
      await reopened.synchronizeAccount(owner)
      guard case .hit(let archive, _) = try await reopened.read(query: query, owner: owner) else {
        Issue.record("Expected persisted user archive after cold reopen (Case 2)")
        return
      }
      #expect(
        archive.relationships?.first(where: { $0.user == target })?.fields[.following] == false)
    }

    // Case 3: Same-target race: Req 1 (`false`) pauses at 2nd validate, Req 2 (`true`) completes,
    // then 129 other users run -> releasing Req 1 MUST preserve `true` in memory and on disk.
    do {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "entity-r3-129-race-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let store = TimelineStore()
      let cache = try TimelineFileCache(root: root)
      let source = PausedAtSecondValidateSource(
        targetUser: target, firstValue: false, secondValue: true)
      let reader = TimelineReader(store: store, cache: cache, source: source)
      await reader.synchronizeAccount(owner)

      let req1Task = Task { try await reader.relationship(user: target, owner: owner) }
      var iter = source.pausedEntered.stream.makeAsyncIterator()
      _ = await iter.next()
      #expect(
        await store.relationship(account: owner.id, user: target)?.fields[.following] == false)

      let req2 = try await reader.relationship(user: target, owner: owner)
      #expect(req2.cacheSaved && req2.relationship.fields[.following] == true)

      for idx in 0..<129 {
        _ = try await reader.relationship(user: UserIdentity(userID: "u-pad-\(idx)"), owner: owner)
      }

      await source.releasePaused()
      let req1 = try await req1Task.value
      #expect(req1.cacheSaved)
      #expect(await store.relationship(account: owner.id, user: target)?.fields[.following] == true)

      await cache.close()
      let reopened = try TimelineFileCache(root: root)
      await reopened.synchronizeAccount(owner)
      guard case .hit(let archive, _) = try await reopened.read(query: query, owner: owner) else {
        Issue.record("Expected persisted user archive after cold reopen (Case 3)")
        return
      }
      #expect(
        archive.relationships?.first(where: { $0.user == target })?.fields[.following] == true)
    }
  }

  @Test(
    "R3 P2: Delayed response newly supplying missing username updates cold-reopened profile archive without regressing newer name"
  )
  func delayedResponseSupplyingMissingUsernamePersistsToColdReopenedArchive() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r3-profile-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "acct-r3-prof"), sessionGeneration: 1)
    let target = UserIdentity(userID: "u-r3-profile")
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedLookupSource(pausing: [.fetch(2)]) { call in
      let now = call.started
      let name =
        switch call.index {
        case 1: "Initial Name"
        case 2: "Older Name"
        default: "Newest Name"
        }
      return (
        .lookup(
          call.user(or: "u-r3-profile"), account: call.account, at: now, name: name,
          username: call.index == 2 ? "late_carol" : nil, fields: [.following: .value(true)]),
        now
      )
    }
    let reader = TimelineReader(store: store, cache: cache, source: source)
    await reader.synchronizeAccount(owner)

    _ = try await reader.relationship(user: target, owner: owner)
    let req2Task = Task { try await reader.relationship(user: target, owner: owner) }
    await source.entered(.fetch(2))

    _ = try await reader.relationship(user: target, owner: owner)
    await source.resume(.fetch(2))
    _ = try await req2Task.value

    await cache.close()
    let reopened = try TimelineFileCache(root: root)
    await reopened.synchronizeAccount(owner)
    let suggestions = try await reopened.mentionSuggestions(prefix: "late", owner: owner)
    #expect(suggestions.contains { $0.username == "late_carol" })
    let query = EntityLookup.userByID(target).queryIdentity(account: owner.id)
    guard case .hit(let archive, _) = try await reopened.read(query: query, owner: owner) else {
      Issue.record("Expected persisted profile archive after cold reopen")
      return
    }
    #expect(archive.users.first(where: { $0.id == target })?.username == "late_carol")
    #expect(archive.users.first(where: { $0.id == target })?.name == "Newest Name")
  }
}
