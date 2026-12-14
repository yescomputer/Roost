import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import RoostTestSupport
import RoostUI
import Synchronization
import Testing

@testable import RoostLive

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct ProfileReadOrderingTests {
  @Test(arguments: [false, true], [false, true])
  func freshReadStartedBeforeUnknownCannotUnlockAnotherServiceWrite(
    _ desired: Bool, _ duringWrite: Bool
  ) async throws {
    let s = try await ProfileServiceTestSystem.make(.timeout)
    defer { s.base.close() }
    await s.transport.configure(fault: .timeout, retweets: !desired)
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureRead { n in
      if n == 1 {
        entered.send(())
        try await release.wait()
      }
    }
    let writeEntered = TestEvents<Void>()
    let writeRelease = TestSuspension()
    if duringWrite {
      await s.transport.configureWrite {
        writeEntered.send(())
        try await writeRelease.wait()
      }
    }
    let write: Task<PostActionResult<ProfileRelationshipRead>, Never>?
    if duringWrite {
      write = Task { await s.source.changeReposts(desired, target: s.target, owner: s.owner) }
      _ = try await writeEntered.next()
    } else {
      write = nil
    }
    let earlier = Task { try await s.source.relationship(s.target, owner: s.owner, fresh: true) }
    _ = try await entered.next()
    writeRelease.release()
    let unknown: PostActionResult<ProfileRelationshipRead>
    if let write {
      unknown = await write.value
    } else {
      unknown = await s.source.changeReposts(desired, target: s.target, owner: s.owner)
    }
    #expect(unknown.outcome == .unknown && unknown.dispatched)
    release.release()
    _ = try await earlier.value
    await s.transport.configure(fault: .none)
    await s.transport.configureWrite {}
    let blocked = await s.source.changeReposts(!desired, target: s.target, owner: s.owner)
    #expect(blocked.outcome == .unknown && blocked.dispatched)
    #expect(await s.transport.writes == 1)
    let checked = try await s.source.relationship(s.target, owner: s.owner, fresh: true)
    #expect(checked.value.wantRetweets == desired)
    let explicit = await s.source.changeReposts(!desired, target: s.target, owner: s.owner)
    #expect(explicit.outcome == .confirmed(.ack))
    #expect(await s.transport.writes == 2)
  }

  @Test(arguments: [false, true])
  func confirmationNeedsNoReadWhileAnOrdinaryGETIsSuspended(_ desired: Bool) async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    await s.transport.configure(retweets: !desired)
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureRead { n in
      if n == 1 {
        entered.send(())
        try await release.wait()
      }
    }
    let old = Task { try await s.source.relationship(s.target, owner: s.owner, fresh: false) }
    _ = try await entered.next()
    let baseline = await s.transport.reads
    let result = await s.source.changeReposts(desired, target: s.target, owner: s.owner)
    #expect(result.outcome == .confirmed(.ack) && result.value?.value.wantRetweets == desired)
    // The write's own answer confirms it; it reads nothing before or after.
    #expect(await s.transport.reads == baseline)
    let consumer = Task { try await s.source.relationship(s.target, owner: s.owner, fresh: false) }
    release.release()
    let a = try await old.value
    let b = try await consumer.value
    // A late ordinary consumer can share the old HTTP, but cannot give it a newer order.
    if a.observation == b.observation { #expect(b.value.wantRetweets == !desired) }
    let binding = try await s.bind()
    let confirmed = try #require(result.value)
    try await s.store.applyProfileRelationship(
      confirmed.value, observation: confirmed.observation, account: s.owner)
    try await s.store.applyProfileRelationship(
      a.value, observation: a.observation, account: s.owner)
    #expect(
      try await s.store.snapshot(binding).relationships[s.target]?.fields[.wantsReposts] == desired)
    #expect(await s.transport.writes == 1)
  }
  @Test(arguments: [false, true])
  func lateConfirmationInstallationCannotReplaceANewerIndependentRead(_ desired: Bool) async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let binding = try await s.bind()
    let result = await s.source.changeReposts(desired, target: s.target, owner: s.owner)
    let earlier = try #require(result.value)
    await s.transport.configure(retweets: !desired)
    let later = try await s.source.relationship(s.target, owner: s.owner, fresh: true)
    #expect(try #require(later.observation).sequence > #require(earlier.observation).sequence)
    try await s.store.applyProfileRelationship(
      later.value, observation: later.observation, account: s.owner)
    try await s.store.applyProfileRelationship(
      earlier.value, observation: earlier.observation, account: s.owner)
    #expect(
      try await s.store.snapshot(binding).relationships[s.target]?.fields[.wantsReposts] == !desired
    )
  }
  @Test func concurrentFreshConsumersHaveIndependentTransportsAndCancellation() async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureRead { n in
      if n == 1 {
        entered.send(())
        try await release.wait()
      }
    }
    let first = Task { try await s.source.relationship(s.target, owner: s.owner, fresh: true) }
    _ = try await entered.next()
    await s.transport.configure(retweets: false)
    let second = try await s.source.relationship(s.target, owner: s.owner, fresh: true)
    first.cancel()
    release.release()
    _ = try? await first.value
    #expect(second.value.wantRetweets == false)
    #expect(await s.transport.reads == 2)
    #expect(await s.transport.writes == 0)
  }
  @Test(arguments: [false, true])
  func currentAndOldCancellationAtRelationshipModelOnlyFinishTheirOwnGeneration(_ old: Bool)
    async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    _ = try await s.bind()
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureRead { n in
      if n == 1 {
        entered.send(())
        try await release.wait()
      }
    }
    let first = Task { await model.refresh(target) }
    _ = try await entered.next()
    if old {
      await s.transport.configure(retweets: false)
      await model.refresh(target)
    }
    first.cancel()
    release.release()
    await first.value
    #expect(!model.busy.contains(target))
    if old {
      #expect(model.values[target]?.value.wantRetweets == false)
    } else {
      #expect(model.values[target] == nil && !model.failed.contains(target))
    }
  }
  @Test(arguments: ["about", "context"], [false, true])
  func boundReadModelsRejectStopLateSuccessAndFailure(_ route: String, _ failing: Bool) async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureAnyRead { _ in
      entered.send(())
      try await release.wait()
      if failing { throw URLError(.networkConnectionLost) }
    }
    if route == "about" {
      let model = ProfileReadModel<AccountAbout>(fetch: {
        try await s.details.about(s.target, username: "synthetic", owner: s.owner)
      })
      let job = Task { await model.load() }
      _ = try await entered.next()
      model.stop()
      release.release()
      await job.value
      #expect(model.value == nil && !model.loading && !model.failed)
    } else {
      let model = ProfileReadModel<FollowingContextPage>(fetch: {
        try await s.details.followingContext(s.target, owner: s.owner)
      })
      let job = Task { await model.load() }
      _ = try await entered.next()
      model.stop()
      release.release()
      await job.value
      #expect(model.value == nil && !model.loading && !model.failed)
    }
  }
  @Test(arguments: ["about", "context"])
  func currentReadCancellationAlwaysEndsLoading(_ route: String) async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureAnyRead { _ in
      entered.send(())
      try await release.wait()
    }
    if route == "about" {
      let model = ProfileReadModel<AccountAbout>(fetch: {
        try await s.details.about(s.target, username: "synthetic", owner: s.owner)
      })
      let job = Task { await model.load() }
      _ = try await entered.next()
      job.cancel()
      release.release()
      await job.value
      #expect(!model.loading && !model.failed && model.value == nil)
    } else {
      let model = ProfileReadModel<FollowingContextPage>(fetch: {
        try await s.details.followingContext(s.target, owner: s.owner)
      })
      let job = Task { await model.load() }
      _ = try await entered.next()
      job.cancel()
      release.release()
      await job.value
      #expect(!model.loading && !model.failed && model.value == nil)
    }
  }
  @Test func activateAwayAndBackDoesNotRecycleAReadTicket() async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    _ = try await s.bind()
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureRead { n in
      if n == 1 {
        entered.send(())
        try await release.wait()
      }
    }
    let first = Task { await model.refresh(target) }
    _ = try await entered.next()
    model.invalidate()
    let renewed = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    await s.transport.configure(retweets: false)
    await renewed.refresh(target)
    release.release()
    await first.value
    #expect(renewed.values[target]?.value.wantRetweets == false && !renewed.busy.contains(target))
  }
  @Test(arguments: ["about", "context"], [false, true])
  func laterRefreshWinsOverOldSuccessFailureAndOldCancellation(_ route: String, _ failing: Bool)
    async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    let once = Mutex(false)
    await s.transport.configureAnyRead { _ in
      let first = once.withLock { value in
        let old = value
        value = true
        return !old
      }
      if first {
        entered.send(())
        try await release.wait()
        if failing { throw URLError(.networkConnectionLost) }
      }
    }
    if route == "about" {
      let model = ProfileReadModel<AccountAbout>(fetch: {
        try await s.details.about(s.target, username: "synthetic", owner: s.owner)
      })
      let first = Task { await model.load() }
      _ = try await entered.next()
      await s.transport.overrides(
        about: .object([
          "data": .object([
            "user_result_by_screen_name": .object([
              "result": .object([
                "__typename": .string("User"), "rest_id": .string(s.target.userID),
                "core": .object(["screen_name": .string("synthetic")]),
                "about_profile": .object(["source": .string("SYNTHETIC newer")]),
              ])
            ])
          ])
        ]))
      await model.load()
      first.cancel()
      release.release()
      await first.value
      #expect(model.value?.source == "SYNTHETIC newer" && !model.loading && !model.failed)
    } else {
      let model = ProfileReadModel<FollowingContextPage>(fetch: {
        try await s.details.followingContext(s.target, owner: s.owner)
      })
      let first = Task { await model.load() }
      _ = try await entered.next()
      await s.transport.overrides(
        context: .object([
          "users": .array([]), "total_count": .integer(0), "next_cursor_str": .string("0"),
        ]))
      await model.load()
      first.cancel()
      release.release()
      await first.value
      #expect(
        model.value?.totalCount == 0 && model.value?.users.isEmpty == true && !model.loading
          && !model.failed)
    }
  }

}

extension ProfileReadOrderingTests {
  @Test func automaticPreferenceReadsCoalesceAndSurviveHeaderCancellation() async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    _ = try await s.bind()
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureRead { _ in
      entered.send(())
      try await release.wait()
    }
    let firstHeader = Task { await model.refreshIfNeeded(target, followed: true) }
    _ = try await entered.next()
    firstHeader.cancel()
    let rebuilding = TestEvents<Void>()
    let rebuiltHeader = Task {
      rebuilding.send(())
      await model.refreshIfNeeded(target, followed: true)
    }
    _ = try await rebuilding.next()
    await model.refreshIfNeeded(target, followed: true, active: false)
    #expect(await s.transport.reads == 1)
    release.release()
    await firstHeader.value
    await rebuiltHeader.value
    #expect(model.values[target]?.value.wantRetweets == true)
    #expect(model.canChange(target, followed: true))
    for _ in 0..<5 {
      await model.refreshIfNeeded(target, followed: true, active: false)
      await model.refreshIfNeeded(target, followed: true)
    }
    #expect(await s.transport.reads == 1)
    #expect(await s.transport.writes == 0)
  }

  @Test(arguments: ["partial", "failure"])
  func onlyIncompleteOrFailedAutomaticPreferencesReadAgain(_ response: String) async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    _ = try await s.bind()
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    if response == "partial" {
      await s.transport.overrides(relationship: .array([await s.transport.relationship(nil)]))
    } else {
      await s.transport.configureRead { _ in throw UserActionError.unavailable }
    }
    await model.refreshIfNeeded(target, followed: true)
    // A failed reviewed GET read uses every attempt of the relationship read's retry policy
    // before it is reported; an incomplete answer is reported after its one read.
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb074Web1))
    let attempts = try ReviewedTypeaheadCatalog.make(
      record, url: try #require(record.baseURL),
      browser: BrowserProfile(
        userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    ).endpoint.retry.maximumAttempts
    let failedReads = response == "failure" ? attempts : 1
    #expect(await s.transport.reads == failedReads)
    #expect(model.failed.contains(target) && !model.canChange(target, followed: true))
    await s.transport.overrides()
    await s.transport.configureRead { _ in }
    await model.refreshIfNeeded(target, followed: true)
    for _ in 0..<5 { await model.refreshIfNeeded(target, followed: true) }
    #expect(await s.transport.reads == failedReads + 1)
    #expect(!model.failed.contains(target) && model.canChange(target, followed: true))
    // The visible Retry action remains an explicit fresh read, even with a previous value.
    await model.refresh(target)
    #expect(await s.transport.reads == failedReads + 2)
  }

  @Test func automaticPreferencesRespectInactivityRelationshipInvalidationAndAccountActivation()
    async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    _ = try await s.bind()
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    await model.refreshIfNeeded(target, followed: false)
    await model.refreshIfNeeded(target, followed: true, active: false)
    let cancelledHeader = Task { await model.refreshIfNeeded(target, followed: true) }
    cancelledHeader.cancel()
    await cancelledHeader.value
    #expect(await s.transport.reads == 0)
    await model.refreshIfNeeded(target, followed: true)
    await model.refreshIfNeeded(target, followed: true)
    #expect(await s.transport.reads == 1)
    model.relationshipChanged(target)
    await s.transport.configure(retweets: false)
    await model.refreshIfNeeded(target, followed: true)
    #expect(await s.transport.reads == 2)
    #expect(model.values[target]?.value.wantRetweets == false)
    model.invalidate()
    let renewed = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    await renewed.refreshIfNeeded(target, followed: true)
    #expect(await s.transport.reads == 3)
  }

  @Test func inactiveProfileAndContextDoNotIssueReadsAndActivationLoadsThroughTheirLiveServices()
    async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    _ = try await s.bind()
    let relations = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    let context = ProfileReadModel<FollowingContextPage>(fetch: {
      try await s.details.followingContext(s.target, owner: s.owner)
    })
    await relations.refresh(target, active: false)
    await context.load(active: false)
    #expect(await s.transport.requests.isEmpty)
    #expect(relations.values.isEmpty && context.value == nil && !context.loading)
    await relations.refresh(target, active: true)
    await context.load(active: true)
    #expect(relations.values[target]?.value.following == true && context.value?.totalCount == 7)
    let reads = await s.transport.requests.count
    await relations.refresh(target, active: false)
    await context.load(active: false)
    #expect(await s.transport.requests.count == reads)
    #expect(context.value?.totalCount == 7 && !context.loading)
  }
}
