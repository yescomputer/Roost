import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostUI
import Synchronization
import Testing

private final class HeldWriteMaterial: WebClientMaterialProviding, Sendable {
  private let base = PostActionTestMaterial(.none)
  private let armed = Mutex(false)
  let held = TestEvents<Void>()
  let release = TestSuspension()
  init() { base.ready.withLock { $0 = true } }
  func arm() { armed.withLock { $0 = true } }
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    let shouldHold = armed.withLock { flag in
      guard flag else { return false }
      flag = false
      return true
    }
    if shouldHold {
      held.send(())
      try await release.wait()
    }
    return try await base.material(for: owner, profile: profile)
  }
  func discard(_ account: AccountID) async {
    await base.discard(account)
  }
}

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
    // However often the 503 settings read was retried, it never read the directory again.
    let failed = Array(await s.transport.requests.dropFirst(4))
    #expect(
      !failed.isEmpty
        && failed.allSatisfy { $0.url?.lastPathComponent == "NotificationSettingsModalQuery" })
    await s.transport.setReadStatus(200)
    await model.loadIfNeeded("SYNTHETIC-community")
    #expect(model.setting?.pinnedTweet == false && !model.failed)
    // The failure is not reused: one new settings read recovers it.
    #expect(await s.transport.requests.count == 4 + failed.count + 1)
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
  /// A session replaced while its create is on the wire gets no confirmed words, and its cleanup
  /// leaves the dispatched receipt for the account's current session to settle by a later read.
  /// (A session replaced before dispatch is covered by NotificationFilterWriteTests.)
  @Test func replacedSessionDoesNotInstallAWriteOrRetireAnotherOwnersReceipt() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.configure(
      .none, after: { write in if write { _ = try await s.base.loginAgain() } })
    let result = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    #expect(result.dispatched && result.outcome == .unknown && result.value == nil)
    #expect(await s.transport.writes == 1)
    let current = try #require(s.base.accounts.current?.accounts.first?.reference)
    #expect(current != s.base.owner)
    // The journal admits the new session as the app does when the session changes.
    try s.journal.synchronize([current])
    let receipt = try #require(try s.journal.pending(owner: current))
    #expect(receipt.id == result.attempt && receipt.dispatched)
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
    try #require(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })

    await s.transport.configure(.refusal)
    await model.changeAdvanced(.newUsers, to: false)
    #expect(
      model.outcome == .refused([186])
        && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == true
        && model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
        && !model.isPending(.newUsers))
  }

  @Test(arguments: ["quality", "advanced"])
  func cancellingDispatchedWriteEndsPromptlyWithUnknownBarrierAndRecoversAfterLoad(_ route: String)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
    await model.loadIfNeeded()
    await s.transport.arm("POST")
    let first: Task<Void, Never>
    let queued: Task<Void, Never>
    if route == "quality" {
      first = Task { await model.changeQuality(false) }
      _ = try await s.transport.held.next()
      queued = Task { await model.changeQuality(true) }
      try await waitForObservation { model.quality == true }
    } else {
      first = Task { await model.changeAdvanced(.notFollowing, to: true) }
      _ = try await s.transport.held.next()
      queued = Task { await model.changeAdvanced(.newUsers, to: true) }
      try await waitForObservation { model.isPending(.newUsers) }
    }
    // Cancel without releasing the held transport response: the dispatched write must finish
    // promptly while preserving the service's dispatched/unknown barrier contract.
    first.cancel()
    await first.value
    await queued.value
    #expect(!model.busy && model.outcome == .unknown && model.dispatched)
    #expect(await s.transport.writes == 1)
    if route == "quality" {
      #expect(
        model.quality == nil && !model.qualityPending && !model.qualityWritable
          && model.advancedWritable)
      await model.changeQuality(true)
      #expect(await s.transport.writes == 1)
      let blocked = await s.settings.changeQuality(true, owner: s.base.owner)
      #expect(blocked.outcome == .unknown && blocked.dispatched)
      #expect(await s.transport.writes == 1)
      await model.load()
      #expect(model.quality == false && model.qualityWritable)
      await model.changeQuality(true)
      #expect(model.quality == true && model.outcome == .confirmed(.ack) && !model.busy)
      #expect(await s.transport.writes == 2)
    } else {
      #expect(
        model.advanced == nil && model.pendingAdvancedFields.isEmpty && !model.advancedWritable
          && model.qualityWritable)
      await model.changeAdvanced(.newUsers, to: true)
      #expect(await s.transport.writes == 1)
      let blocked = await s.settings.changeAdvanced(.newUsers, value: true, owner: s.base.owner)
      #expect(blocked.outcome == .unknown && blocked.dispatched)
      #expect(await s.transport.writes == 1)
      await model.load()
      #expect(
        model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
          && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == false
          && model.advancedWritable)
      await model.changeAdvanced(.newUsers, to: true)
      #expect(
        model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == true
          && model.outcome == .confirmed(.ack) && !model.busy)
      #expect(await s.transport.writes == 2)
    }
  }

  @Test
  func cancellingQueuedAdvancedWriteSkipsPostWithoutCancellingPredecessorOrReorderingSuccessor()
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    await s.transport.arm("POST")
    let first = Task { await model.changeAdvanced(.notFollowing, to: true) }
    _ = try await s.transport.held.next()
    let second = Task { await model.changeAdvanced(.newUsers, to: true) }
    try await waitForObservation { model.isPending(.newUsers) }
    let third = Task { await model.changeAdvanced(.defaultProfileImage, to: true) }
    try await waitForObservation { model.isPending(.defaultProfileImage) }
    second.cancel()
    await second.value
    #expect(
      !model.isPending(.newUsers)
        && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == false
        && model.isPending(.notFollowing) && model.isPending(.defaultProfileImage)
        && model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
        && model.advanced?.values[AdvancedNotificationFilter.defaultProfileImage.rawValue] == true)
    #expect(await s.transport.writes == 1)
    s.transport.release.release()
    await first.value
    await third.value
    #expect(
      !model.busy && model.outcome == .confirmed(.ack) && model.dispatched
        && model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == true
        && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == false
        && model.advanced?.values[AdvancedNotificationFilter.defaultProfileImage.rawValue] == true)
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    try #require(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })
    #expect(
      await s.transport.fields(writeRequests[0]) == [
        AdvancedNotificationFilter.notFollowing.rawValue: "true"
      ])
    #expect(
      await s.transport.fields(writeRequests[1]) == [
        AdvancedNotificationFilter.defaultProfileImage.rawValue: "true"
      ])
  }

  @Test func cancellingQueuedSameFieldToggleRestoresSurvivingIntentAndPreservesFIFO() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    await s.transport.arm("POST")
    let first = Task { await model.changeQuality(false) }
    _ = try await s.transport.held.next()
    let second = Task { await model.changeQuality(true) }
    try await waitForObservation { model.quality == true }
    let third = Task { await model.changeQuality(false) }
    try await waitForObservation { model.quality == false }
    third.cancel()
    await third.value
    #expect(model.quality == true && model.qualityPending)
    #expect(await s.transport.writes == 1)
    s.transport.release.release()
    await first.value
    await second.value
    #expect(
      !model.busy && model.quality == true && model.outcome == .confirmed(.ack) && model.dispatched)
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    try #require(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })
    // The reviewed account/settings form also asks for six response fields.
    for (request, enabled) in zip(writeRequests, [false, true]) {
      let form = await s.transport.fields(request)
      #expect(
        form == [
          "include_alt_text_compose": "true", "include_ext_dm_av_call_settings": "true",
          "include_mention_filter": "true", "include_nsfw_admin_flag": "true",
          "include_nsfw_user_flag": "true", "include_ranked_timeline": "true",
          QualityFilterSetting.formField: QualityFilterSetting.formValue(enabled),
        ])
    }
  }

  @Test func cancellingBeforeDispatchRollsBackWithoutUnknownBarrierAndAllowsQueuedSuccessor()
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let material = HeldWriteMaterial()
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: s.transport,
        scheduler: try RequestScheduler(maximumRequests: 200, maximumPerOrigin: 30)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let settings = LiveNotificationSettings(context: context)
    let model = NotificationFiltersModel(source: settings, owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    material.arm()
    let first = Task { await model.changeAdvanced(.notFollowing, to: true) }
    _ = try await material.held.next()
    let second = Task { await model.changeAdvanced(.newUsers, to: true) }
    try await waitForObservation { model.isPending(.newUsers) }
    first.cancel()
    await first.value
    await second.value
    #expect(
      !model.busy && model.advancedWritable && model.outcome == .confirmed(.ack) && model.dispatched
        && model.advanced?.values[AdvancedNotificationFilter.notFollowing.rawValue] == false
        && model.advanced?.values[AdvancedNotificationFilter.newUsers.rawValue] == true)
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    try #require(writeRequests.count == 1 && writeRequests[0].httpMethod == "POST")
    #expect(
      await s.transport.fields(writeRequests[0]) == [
        AdvancedNotificationFilter.newUsers.rawValue: "true"
      ])
    let ready = TestEvents<Void>()
    let go = TestSuspension()
    let preCancelled = Task {
      ready.send(())
      try? await go.wait()
      await model.changeQuality(false)
    }
    _ = try await ready.next()
    preCancelled.cancel()
    go.release()
    await preCancelled.value
    #expect(model.quality == true && !model.busy && model.qualityWritable)
    #expect(await s.transport.writes == 1)
  }

  @Test func stoppingModelCancelsDispatchedWritePromptlyAndDropsQueuedWrites() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = NotificationFiltersModel(source: s.settings, owner: s.base.owner)
    await model.loadIfNeeded()
    await s.transport.arm("POST")
    let first = Task { await model.changeAdvanced(.notFollowing, to: true) }
    _ = try await s.transport.held.next()
    let second = Task { await model.changeAdvanced(.newUsers, to: true) }
    try await waitForObservation { model.isPending(.newUsers) }
    model.stop()
    await first.value
    await second.value
    #expect(
      model.isInvalidated && !model.busy && model.quality == nil && model.advanced == nil
        && model.outcome == nil && !model.dispatched)
    #expect(await s.transport.writes == 1)
  }
}
