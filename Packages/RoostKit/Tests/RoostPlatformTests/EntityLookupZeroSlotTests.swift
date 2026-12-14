import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPersistence
import Testing

private actor RecordingLookupSource: TimelineDataSource {
  var queries: [QueryIdentity] = []
  var validated = 0
  var released = 0

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    queries.append(ticket.binding.query)
    let account = ticket.binding.account
    let lease = RequestLease(
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation,
      requestID: ticket.requestID)
    var entities = EntityDelta()
    if ticket.binding.query.timeline == .userLookupID, let id = ticket.binding.query.owner {
      let user = UserIdentity(userID: id)
      var userPatch = UserPatch(id: user, fetchedAt: .now)
      userPatch.name = .value("Test User")
      userPatch.username = .value("carol_\(id)")
      userPatch.visibility = .value(.visible)
      entities.users = [userPatch]
      entities.relationships = [
        RelationshipPatch(
          account: account.id, user: user, fetchedAt: .now,
          fields: [.following: .value(true), .muted: .value(false)])
      ]
    }
    let batch = NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction, instructions: []),
      issues: [])
    return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: .now)
  }

  func validate(_ lease: RequestLease) async throws {
    validated += 1
  }

  func release(_ lease: RequestLease) async {
    released += 1
  }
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
    let source = RecordingLookupSource()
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
    actor GatedLookupSource: TimelineDataSource {
      let entered = AsyncStream<Void>.makeStream()
      private var resumeContinuation: CheckedContinuation<Void, Never>?
      private var shouldResume = false
      var released = 0

      func releaseGate() {
        shouldResume = true
        resumeContinuation?.resume()
        resumeContinuation = nil
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        entered.continuation.yield(())
        if !shouldResume {
          await withCheckedContinuation { resumeContinuation = $0 }
        }
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? account.id.userID)
        var userPatch = UserPatch(id: user, fetchedAt: .now)
        userPatch.name = .value("Stale Name")
        userPatch.username = .value("alice")
        userPatch.visibility = .value(.visible)
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [
          RelationshipPatch(
            account: account.id, user: user, fetchedAt: .now, fields: [.following: .value(true)])
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: .now)
      }

      func validate(_ lease: RequestLease) async throws {}
      func release(_ lease: RequestLease) async { released += 1 }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-order-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = GatedLookupSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-1"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "acct-1")
    await reader.synchronizeAccount(owner)

    // Start older relationship lookup and pause inside fetch.
    let lookupTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    var iter = source.entered.stream.makeAsyncIterator()
    _ = await iter.next()

    // A newer confirmed profile update lands while the older lookup is still in flight.
    var newerPatch = UserPatch(id: targetUser, fetchedAt: .now)
    newerPatch.name = .value("Fresh Confirmed Name")
    newerPatch.username = .value("alice")
    newerPatch.visibility = .value(.visible)
    let applied = try await store.applyOwnProfile(newerPatch, account: owner)
    #expect(applied.name == "Fresh Confirmed Name")

    // Resume the older lookup; request-start order must preserve "Fresh Confirmed Name".
    await source.releaseGate()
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
    actor PausingLookupSource: TimelineDataSource {
      let entered = AsyncStream<Void>.makeStream()
      private var resumeContinuation: CheckedContinuation<Void, Never>?
      private var shouldResume = false
      var released = 0

      func releaseGate() {
        shouldResume = true
        resumeContinuation?.resume()
        resumeContinuation = nil
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        entered.continuation.yield(())
        if !shouldResume {
          await withCheckedContinuation { resumeContinuation = $0 }
        }
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? "u9")
        var userPatch = UserPatch(id: user, fetchedAt: .now)
        userPatch.name = .value("Ghost User")
        userPatch.username = .value("ghost")
        userPatch.visibility = .value(.visible)
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [
          RelationshipPatch(
            account: account.id, user: user, fetchedAt: .now, fields: [.following: .value(true)])
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: .now)
      }

      func validate(_ lease: RequestLease) async throws {}
      func release(_ lease: RequestLease) async { released += 1 }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-remove-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = PausingLookupSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-gone"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u9")
    await reader.synchronizeAccount(owner)

    let lookupTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    var iter = source.entered.stream.makeAsyncIterator()
    _ = await iter.next()

    // Account is removed from both memory store and file cache while lookup is in flight.
    await store.removeAccount(owner.id)
    try await cache.clear(account: owner.id)

    await source.releaseGate()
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
    actor OrderedRelationshipSource: TimelineDataSource {
      let firstEntered = AsyncStream<Void>.makeStream()
      let thirdEntered = AsyncStream<Void>.makeStream()
      private var callCount = 0
      private var firstContinuation: CheckedContinuation<Void, Never>?
      private var thirdContinuation: CheckedContinuation<Void, Never>?
      private var firstReleased = false
      private var thirdReleased = false
      var released = 0

      func releaseFirst() {
        firstReleased = true
        firstContinuation?.resume()
        firstContinuation = nil
      }

      func releaseThird() {
        thirdReleased = true
        thirdContinuation?.resume()
        thirdContinuation = nil
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        callCount += 1
        let index = callCount
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? "u-r3")
        let baseNow = Date()
        var userPatch = UserPatch(
          id: user, fetchedAt: index == 1 ? baseNow.addingTimeInterval(60) : baseNow)
        userPatch.username = .value("carol")
        userPatch.visibility = .value(.visible)
        let relPatch: RelationshipPatch
        if index == 1 {
          // Request 1 starts FIRST (lower ticket.order) but pauses and finishes with a LATER
          // fetchedAt and stale following: true + stale name.
          firstEntered.continuation.yield(())
          if !firstReleased {
            await withCheckedContinuation { firstContinuation = $0 }
          }
          userPatch.name = .value("Older Lookup Name")
          relPatch = RelationshipPatch(
            account: account.id, user: user, fetchedAt: baseNow.addingTimeInterval(60),
            fields: [.following: .value(true)])
        } else if index == 2 {
          // Request 2 starts SECOND (higher ticket.order) and completes first with following: false.
          userPatch.name = .value("Newer Lookup Name")
          relPatch = RelationshipPatch(
            account: account.id, user: user, fetchedAt: baseNow,
            fields: [.following: .value(false)])
        } else {
          // Request 3 starts BEFORE a confirmed cache.saveRelationship(muted: false), pauses,
          // and returns muted: true with a LATER fetchedAt.
          thirdEntered.continuation.yield(())
          if !thirdReleased {
            await withCheckedContinuation { thirdContinuation = $0 }
          }
          userPatch.name = .value("Newer Lookup Name")
          relPatch = RelationshipPatch(
            account: account.id, user: user, fetchedAt: baseNow.addingTimeInterval(120),
            fields: [.muted: .value(true)])
        }
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [relPatch]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: baseNow)
      }

      func validate(_ lease: RequestLease) async throws {}
      func release(_ lease: RequestLease) async { released += 1 }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r3-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = OrderedRelationshipSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r3"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u-r3")
    await reader.synchronizeAccount(owner)

    let firstTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    var firstIter = source.firstEntered.stream.makeAsyncIterator()
    _ = await firstIter.next()

    // Request 2 completes while Request 1 is paused in flight.
    let secondResult = try await reader.relationship(user: targetUser, owner: owner)
    #expect(secondResult.relationship.fields[.following] == false)
    #expect(secondResult.cacheSaved)

    // Resume Request 1: its raw response carries following: true, but neither memory nor disk
    // may regress from Request 2's following: false or Newer Lookup Name.
    await source.releaseFirst()
    let firstResult = try await firstTask.value
    #expect(firstResult.relationship.fields[.following] == true)
    #expect(
      await store.relationship(account: owner.id, user: targetUser)?.fields[.following] == false)

    // Start Request 3 (muted: true with later fetchedAt), pause it, then persist a confirmed
    // muted: false relationship directly into the cache overlay.
    let thirdTask = Task { try await reader.relationship(user: targetUser, owner: owner) }
    var thirdIter = source.thirdEntered.stream.makeAsyncIterator()
    _ = await thirdIter.next()

    var confirmedMuted = UserRelationship(account: owner.id, user: targetUser)
    confirmedMuted.fields[.muted] = false
    confirmedMuted.fetchedAt = Date()
    try await cache.saveRelationship(confirmedMuted, owner: owner)

    await source.releaseThird()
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
    actor SecondValidateCancellingSource: TimelineDataSource {
      let secondValidateEntered = AsyncStream<Void>.makeStream()
      private var validateCount = 0
      private var resumeContinuation: CheckedContinuation<Void, Never>?
      private var shouldResume = false
      var released = 0

      func releaseSecondValidate() {
        shouldResume = true
        resumeContinuation?.resume()
        resumeContinuation = nil
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? "u-r7")
        var userPatch = UserPatch(id: user, fetchedAt: .now)
        userPatch.name = .value("Cancel Target")
        userPatch.username = .value("cancel_target")
        userPatch.visibility = .value(.visible)
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [
          RelationshipPatch(
            account: account.id, user: user, fetchedAt: .now, fields: [.following: .value(true)])
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: .now)
      }

      func validate(_ lease: RequestLease) async throws {
        validateCount += 1
        if validateCount == 2 {
          secondValidateEntered.continuation.yield(())
          if !shouldResume {
            await withCheckedContinuation { resumeContinuation = $0 }
          }
          try Task.checkCancellation()
        }
      }

      func release(_ lease: RequestLease) async { released += 1 }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r7-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = SecondValidateCancellingSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r7"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u-r7")
    await reader.synchronizeAccount(owner)

    let task = Task { try await reader.relationship(user: targetUser, owner: owner) }
    var iter = source.secondValidateEntered.stream.makeAsyncIterator()
    _ = await iter.next()

    task.cancel()
    await source.releaseSecondValidate()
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
    actor FloorRecordingSource: TimelineDataSource {
      var recordedFloors: [ContinuousClock.Instant?] = []
      var released = 0

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        recordedFloors.append(ticket.readNotBefore)
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? "u-r12")
        var entities = EntityDelta()
        entities.relationships = [
          RelationshipPatch(
            account: account.id, user: user, fetchedAt: .now, fields: [.muted: .value(true)])
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: .now)
      }

      func validate(_ lease: RequestLease) async throws {}
      func release(_ lease: RequestLease) async { released += 1 }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r12-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = FloorRecordingSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r12"), sessionGeneration: 1)
    let targetUser = UserIdentity(userID: "u-r12")
    await reader.synchronizeAccount(owner)

    let floor = ContinuousClock.now
    _ = try await reader.relationship(user: targetUser, owner: owner)
    _ = try await reader.relationship(user: targetUser, owner: owner, notBefore: floor)

    let floors = await source.recordedFloors
    try #require(floors.count == 2)
    #expect(floors[0] == nil)
    #expect(floors[1] == floor)
    #expect(await source.released == 2)
  }

  @Test(
    "R13: Credential rotation rejects stale entity lookup at both memory commit and disk write boundaries"
  )
  func credentialRotationRejectsStaleCommitAndDiskWrite() async throws {
    actor RotatingRevisionSource: TimelineDataSource {
      var failOnValidateCall: Int?
      var leaseRevision: UInt64 = 1
      var validateCalls = 0
      var released = 0

      func configure(failOnValidateCall: Int?, leaseRevision: UInt64) {
        self.failOnValidateCall = failOnValidateCall
        self.leaseRevision = leaseRevision
        self.validateCalls = 0
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(
            account: account, audience: .xWeb, mode: .cookie, revision: leaseRevision),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? "u-r13")
        var userPatch = UserPatch(id: user, fetchedAt: .now)
        userPatch.name = .value("Stale Cred User")
        userPatch.username = .value("stale_cred")
        userPatch.visibility = .value(.visible)
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [
          RelationshipPatch(
            account: account.id, user: user, fetchedAt: .now, fields: [.following: .value(true)])
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: .now)
      }

      func validate(_ lease: RequestLease) async throws {
        validateCalls += 1
        if validateCalls == failOnValidateCall {
          throw RequestFailure.superseded
        }
      }

      func release(_ lease: RequestLease) async { released += 1 }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r13-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = RotatingRevisionSource()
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
    actor ThreeRequestSource: TimelineDataSource {
      let secondEntered = AsyncStream<Void>.makeStream()
      private var call = 0
      private var secondContinuation: CheckedContinuation<Void, Never>?
      private var secondReleased = false
      var released = 0

      func releaseSecond() {
        secondReleased = true
        secondContinuation?.resume()
        secondContinuation = nil
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        call += 1
        let idx = call
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? "u-r3-p1")
        let now = Date()
        var userPatch = UserPatch(id: user, fetchedAt: now)
        userPatch.name = .value("Partial User")
        userPatch.username = .value("partial_user")
        userPatch.visibility = .value(.visible)
        let fields: [RelationshipField: FieldInput<Bool>]
        if idx == 1 {
          fields = [.following: .value(false)]
        } else if idx == 2 {
          secondEntered.continuation.yield(())
          if !secondReleased {
            await withCheckedContinuation { secondContinuation = $0 }
          }
          fields = [.following: .value(true)]
        } else {
          // Request 3 starts AFTER Request 2 and completes first, supplying ONLY wantsReposts.
          fields = [.wantsReposts: .value(true)]
        }
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [
          RelationshipPatch(account: account.id, user: user, fetchedAt: now, fields: fields)
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: now)
      }

      func validate(_ lease: RequestLease) async throws {}
      func release(_ lease: RequestLease) async { released += 1 }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r3-p1-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ThreeRequestSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let owner = AccountRef(id: AccountID(userID: "acct-r3-p1"), sessionGeneration: 1)
    let target = UserIdentity(userID: "u-r3-p1")
    await reader.synchronizeAccount(owner)

    // 1. Req 1 commits following=false.
    let r1 = try await reader.relationship(user: target, owner: owner)
    #expect(r1.cacheSaved && r1.relationship.fields[.following] == false)

    // 2. Req 2 (following=true) starts and pauses.
    let r2Task = Task { try await reader.relationship(user: target, owner: owner) }
    var iter = source.secondEntered.stream.makeAsyncIterator()
    _ = await iter.next()

    // 3. Req 3 (wantsReposts=true ONLY) completes first.
    let r3 = try await reader.relationship(user: target, owner: owner)
    #expect(r3.cacheSaved && r3.relationship.fields[.wantsReposts] == true)

    // 4. Resume Req 2: memory AND cold-reopened disk MUST agree on following=true & wantsReposts=true!
    await source.releaseSecond()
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
    let source = RecordingLookupSource()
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
    let removedLease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 2),
      queryGeneration: storeTicket.generation, requestID: storeTicket.requestID)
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
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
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
    actor ComplementaryProfileSource: TimelineDataSource {
      let secondEntered = AsyncStream<Void>.makeStream()
      private var call = 0
      private var secondContinuation: CheckedContinuation<Void, Never>?
      private var secondReleased = false

      func releaseSecond() {
        secondReleased = true
        secondContinuation?.resume()
        secondContinuation = nil
      }

      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        call += 1
        let idx = call
        let account = ticket.binding.account
        let lease = RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation, requestID: ticket.requestID)
        let user = UserIdentity(userID: ticket.binding.query.owner ?? "u-r3-profile")
        let now = Date()
        var userPatch = UserPatch(id: user, fetchedAt: now)
        userPatch.visibility = .value(.visible)
        if idx == 1 {
          userPatch.name = .value("Initial Name")
        } else if idx == 2 {
          secondEntered.continuation.yield(())
          if !secondReleased {
            await withCheckedContinuation { secondContinuation = $0 }
          }
          userPatch.name = .value("Older Name")
          userPatch.username = .value("late_carol")
        } else {
          userPatch.name = .value("Newest Name")
        }
        var entities = EntityDelta()
        entities.users = [userPatch]
        entities.relationships = [
          RelationshipPatch(
            account: account.id, user: user, fetchedAt: now, fields: [.following: .value(true)])
        ]
        return TimelineReadDelivery(
          batch: NormalizedBatch(
            entities: entities,
            patch: TimelinePatch(
              query: ticket.binding.query, direction: ticket.direction, instructions: []),
            issues: []),
          lease: lease, receivedAt: now)
      }

      func validate(_ lease: RequestLease) async throws {}
      func release(_ lease: RequestLease) async {}
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "entity-r3-profile-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "acct-r3-prof"), sessionGeneration: 1)
    let target = UserIdentity(userID: "u-r3-profile")
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let source = ComplementaryProfileSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    await reader.synchronizeAccount(owner)

    _ = try await reader.relationship(user: target, owner: owner)
    let req2Task = Task { try await reader.relationship(user: target, owner: owner) }
    var iter = source.secondEntered.stream.makeAsyncIterator()
    _ = await iter.next()

    _ = try await reader.relationship(user: target, owner: owner)
    await source.releaseSecond()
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
