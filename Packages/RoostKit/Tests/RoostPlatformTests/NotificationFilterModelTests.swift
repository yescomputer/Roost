import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct NotificationFilterModelTests {
  @Test(arguments: ["keywords", "settings"])
  func automaticSettingsReadsSurviveReconstructionAndFailureKeepsValuesButBlocksWrites(
    _ route: String
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let words = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
    let settings = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
    let load: @MainActor () async -> Void = {
      if route == "keywords" { await words.loadIfNeeded() } else { await settings.loadIfNeeded() }
    }
    let known: @MainActor () -> Bool = {
      route == "keywords" ? words.loaded : settings.quality != nil && settings.advanced != nil
    }
    let writable: @MainActor () -> Bool = {
      route == "keywords" ? words.writable : settings.writable
    }
    await s.transport.arm(route == "keywords" ? "keywords" : "quality")
    let first = Task { await load() }
    _ = try await s.transport.held.next()
    let rebuilt = Task { await load() }
    first.cancel()
    s.transport.release.release()
    await first.value
    await rebuilt.value
    for _ in 0..<3 { await load() }
    #expect(known() && writable())
    // Keywords reads the word list and discouraged terms; settings reads quality and advanced.
    #expect(await s.transport.requests.count == 2)

    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configure(
      .none,
      after: { _ in
        entered.send(())
        try await release.wait()
        throw URLError(.notConnectedToInternet)
      })
    let refresh = Task {
      if route == "keywords" { await words.load() } else { await settings.load() }
    }
    _ = try await entered.next()
    // The shown values stay through the refresh and its failure; writes wait for a read.
    #expect(known() && !writable())
    release.release()
    await refresh.value
    #expect(known() && !writable())
    await s.transport.configure(.none)
    await load()
    #expect(known() && writable())
    let count = await s.transport.requests.count
    await load()
    #expect(await s.transport.requests.count == count)
  }

  @Test func communityDirectoryAndTargetReadsAreReusedButMissingFieldsRetry() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.setJoined(true)
    let model = CommunityNotificationsModel(source: s.settings, owner: s.base.owner)
    await model.loadIfNeeded()
    for _ in 0..<3 { await model.loadIfNeeded("SYNTHETIC-community") }
    await model.loadIfNeeded()
    await model.loadIfNeeded("SYNTHETIC-community")
    #expect(model.setting?.pinnedTweet == true)
    // The directory once, then one settings read for the community; both are reused.
    #expect(await s.transport.requests.count == 2)
    await s.transport.setPinned(nil)
    await model.load("SYNTHETIC-community")
    #expect(model.setting?.pinnedTweet == nil)
    // Reading one community's setting again does not read the joined directory again.
    #expect(await s.transport.requests.count == 3)
    await s.transport.setPinned("Disabled")
    await model.loadIfNeeded("SYNTHETIC-community")
    #expect(model.setting?.pinnedTweet == false)
    #expect(await s.transport.requests.count == 4)
    await s.transport.setReadStatus(503)
    await model.load("SYNTHETIC-community")
    #expect(model.setting == nil && model.failed && model.directoryLoaded)
    await s.transport.setReadStatus(200)
    await model.loadIfNeeded("SYNTHETIC-community")
    #expect(model.setting?.pinnedTweet == false && !model.failed)
    // The 503 settings read is a reviewed GET and was retried once before failing.
    #expect(await s.transport.requests.count == 7)
  }

  @Test(arguments: ["keywords", "settings", "communities"], [false, true])
  func eachStoppedModelRejectsLateProductionServiceSuccessAndFailure(
    _ route: String, _ failure: Bool
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configure(
      .none,
      after: { _ in
        entered.send(())
        try await release.wait()
        if failure { throw URLError(.networkConnectionLost) }
      })
    if route == "keywords" {
      let model = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
      let job = Task { await model.load() }
      _ = try await entered.next()
      model.stop()
      release.release()
      await job.value
      #expect(
        model.isInvalidated && model.words.isEmpty && !model.loading && !model.failed
          && !model.loaded)
    } else if route == "settings" {
      let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
      let job = Task { await model.load() }
      _ = try await entered.next()
      model.stop()
      release.release()
      await job.value
      #expect(
        model.isInvalidated && model.quality == nil && model.advanced == nil && !model.loading
          && !model.failed)
    } else {
      let model = CommunityNotificationsModel(source: s.settings, owner: s.base.owner)
      let job = Task { await model.load() }
      _ = try await entered.next()
      model.stop()
      release.release()
      await job.value
      #expect(
        model.isInvalidated && model.communities.isEmpty && model.setting == nil && !model.loading
          && !model.failed)
    }
  }
  @Test(arguments: ["keywords", "settings"], [false, true])
  func currentCancelledLoadEndsLoadingAndAllowsAnExplicitNewRead(_ route: String, _ fresh: Bool)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.arm(route == "keywords" ? "keywords" : "quality")
    if route == "keywords" {
      let model = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
      let task = Task { await model.load() }
      _ = try await s.transport.held.next()
      task.cancel()
      s.transport.release.release()
      await task.value
      #expect(!model.loading && !model.failed && !model.loaded)
      if fresh {
        await model.load()
        #expect(model.loaded && model.words.isEmpty)
      }
    } else {
      let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
      let task = Task { await model.load() }
      _ = try await s.transport.held.next()
      task.cancel()
      s.transport.release.release()
      await task.value
      #expect(!model.loading && !model.failed && model.quality == nil)
      if fresh {
        await model.load()
        #expect(model.quality == true && model.advanced != nil)
      }
    }
  }
  @Test func sharedModelUpdateReplacesTheRowAndReopenLoadsTheNewServerIdentity() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let shared = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
    await shared.load()
    await shared.change(.create, intent: NotificationFilterTestSystem.intent())
    await shared.load()
    await shared.load()
    let old = try #require(shared.words.first)
    await shared.change(.update, intent: NotificationFilterTestSystem.intent(.day), target: old)
    let new = try #require(shared.words.first)
    #expect(new.id != old.id && shared.words.count == 1)
    let reopened = MutedKeywordsModel(
      source: LiveMutedKeywords(context: s.context, journal: s.journal), owner: s.base.owner)
    await reopened.load()
    #expect(reopened.words == shared.words && reopened.receipt == nil)
  }
  @Test func unknownCreateCannotOfferAResolutionBeforeANewRecoveryRead() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
    await model.load()
    await s.transport.configure(.timeout)
    await model.change(.create, intent: NotificationFilterTestSystem.intent())
    #expect(model.receipt != nil && !model.recoveryReadReady && !model.writable)
    await model.resolve(candidateID: nil)
    #expect(model.receipt != nil && !model.recoveryReadReady)
    await s.transport.configure(.none)
    await model.load()
    #expect(model.recoveryReadReady && model.words.count == 1)
    await model.resolve(candidateID: try #require(model.words.first?.id))
    #expect(model.receipt == nil && model.writable)
    #expect(await s.transport.writes == 1)
  }
  @Test(arguments: [false, true])
  func replacedSessionDoesNotInstallAWriteOrRetireAnotherOwnersReceipt(_ afterDispatch: Bool)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    if afterDispatch {
      await s.transport.configure(
        .none, after: { write in if write { _ = try await s.base.loginAgain() } })
    } else {
      _ = try await s.base.loginAgain()
    }
    let result = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    #expect(result.dispatched == afterDispatch)
    #expect(await s.transport.writes == (afterDispatch ? 1 : 0))
    if afterDispatch {
      #expect(result.outcome == .unknown && result.value == nil)
    } else {
      guard case .notSent = result.outcome else {
        Issue.record("Old owner dispatched a write")
        return
      }
    }
  }
  @Test(arguments: ["keywords", "settings", "communities"], [false, true])
  func anOlderSuccessOrCancellationCannotReplaceANewerRefresh(_ route: String, _ cancelOld: Bool)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    if route == "keywords" {
      _ = await s.keywords.change(
        .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
      let model = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
      await s.transport.arm("keywords")
      let old = Task { await model.load() }
      _ = try await s.transport.held.next()
      await s.transport.setWords([])
      await model.load()
      #expect(model.loaded && model.words.isEmpty && !model.loading)
      if cancelOld { old.cancel() }
      s.transport.release.release()
      await old.value
      #expect(model.loaded && model.words.isEmpty && !model.failed && !model.loading)
    } else if route == "settings" {
      let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
      await s.transport.arm("quality")
      let old = Task { await model.load() }
      _ = try await s.transport.held.next()
      await s.transport.setQuality(false)
      await model.load()
      #expect(model.quality == false && model.advanced != nil && !model.loading)
      if cancelOld { old.cancel() }
      s.transport.release.release()
      await old.value
      #expect(model.quality == false && !model.failed && !model.loading)
    } else {
      await s.transport.setJoined(true)
      let model = CommunityNotificationsModel(source: s.settings, owner: s.base.owner)
      await s.transport.arm("quality")
      let old = Task { await model.load() }
      _ = try await s.transport.held.next()
      await s.transport.setJoined(false)
      await model.load()
      #expect(model.communities.isEmpty && !model.loading)
      if cancelOld { old.cancel() }
      s.transport.release.release()
      await old.value
      #expect(model.communities.isEmpty && model.setting == nil && !model.failed && !model.loading)
    }
  }
  @Test func aCancelledCommunityRefreshClearsLoadingAndCanBeRetried() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.setJoined(true)
    await s.transport.arm("quality")
    let model = CommunityNotificationsModel(source: s.settings, owner: s.base.owner)
    let task = Task { await model.load() }
    _ = try await s.transport.held.next()
    task.cancel()
    s.transport.release.release()
    await task.value
    #expect(!model.loading && !model.failed && model.communities.isEmpty)
    await model.load()
    #expect(model.communities.count == 1 && !model.loading)
  }

  @Test func test_MODEL_11_unknownValuesNeverBecomeAWriteBaseline() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
    // Before loading, quality is unknown so toggling sends nothing.
    await model.changeQuality(false)
    #expect(model.quality == nil && !model.writable)
    #expect(await s.transport.writes == 0)
    // A failed read keeps the value unknown and blocks writes.
    await s.transport.setReadStatus(503)
    await model.load()
    #expect(model.quality == nil && !model.writable)
    await model.changeQuality(false)
    #expect(await s.transport.writes == 0)
    // After a confirmed read, toggling sends the write and keeps the confirmed value.
    await s.transport.setReadStatus(200)
    await model.load()
    #expect(model.quality == true && model.writable)
    await model.changeQuality(false)
    #expect(model.quality == false)
    #expect(await s.transport.writes == 1)
  }

  @Test func test_MODEL_11_readsAndWritesUseTheConfirmedServerValue() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    #expect(try await s.settings.quality(owner: s.base.owner, fresh: true).value == true)
    let result = await s.settings.changeQuality(false, owner: s.base.owner)
    #expect(result.outcome == .confirmed(.ack))
    #expect(result.value == false)
    #expect(try await s.settings.quality(owner: s.base.owner, fresh: true).value == false)
  }

  @Test func optimisticTogglesQueueAcrossFieldsUseSinglePOSTAndRollBackOnRefusal() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    await s.transport.arm("POST")
    let first = Task { await model.changeAdvanced(.notFollowing, to: true) }
    _ = try await s.transport.held.next()
    #expect(
      model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
        && model.isPending(.notFollowing) && model.advancedWritable)
    let second = Task { await model.changeAdvanced(.newUsers, to: true) }
    try await waitForObservation { model.isPending(.newUsers) }
    #expect(
      model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
        && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == true)
    s.transport.release.release()
    await first.value
    await second.value
    #expect(
      !model.busy
        && model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
        && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == true)
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    #expect(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })

    await s.transport.configure(.refusal)
    await model.changeAdvanced(.newUsers, to: false)
    #expect(
      model.outcome == .refused([186])
        && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == true
        && model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
        && !model.isPending(.newUsers))
  }
}
