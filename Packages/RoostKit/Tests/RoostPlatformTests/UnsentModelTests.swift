import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct UnsentModelTests {
  private actor UnorderedPosts: UnsentPostServing {
    let rows: [UnsentPost]
    init(_ rows: [UnsentPost]) { self.rows = rows }
    func list(_ kind: UnsentKind, owner: AccountRef) -> [UnsentPost] {
      rows.filter { $0.kind == kind }
    }
    func write(
      _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
      owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: @escaping @Sendable () -> Void
    ) throws -> String? {
      throw UnsentError.unavailable
    }
  }
  private actor ScriptedPosts: UnsentPostServing {
    private var lists: [UnsentKind: [[UnsentPost]]]
    init(_ lists: [UnsentKind: [[UnsentPost]]]) { self.lists = lists }
    func list(_ kind: UnsentKind, owner: AccountRef) -> [UnsentPost] {
      guard var queue = lists[kind], !queue.isEmpty else { return [] }
      let next = queue.removeFirst()
      if !queue.isEmpty { lists[kind] = queue }
      return next
    }
    func write(
      _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
      owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: @escaping @Sendable () -> Void
    ) async throws -> String? {
      try await beforeSend()
      onDispatched()
      return operation.isCreate ? "SYNTHETIC-scripted-created" : nil
    }
  }
  private actor WrappingDraftStore: DraftStoring {
    let base: DraftStore
    let overrideDrafts: [Draft]?
    private(set) var reads = 0
    init(_ base: DraftStore, overrideDrafts: [Draft]? = nil) {
      self.base = base
      self.overrideDrafts = overrideDrafts
    }
    func validateOwner(_ owner: AccountRef) async throws {
      try await base.validateOwner(owner)
    }
    func drafts(owner: AccountRef) async throws -> DraftBatch {
      reads += 1
      if let overrideDrafts {
        try await base.validateOwner(owner)
        return DraftBatch(drafts: overrideDrafts, unreadable: [])
      }
      return try await base.drafts(owner: owner)
    }
    func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
      try await base.draft(id, owner: owner)
    }
    func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
      try await base.save(draft, owner: owner)
    }
    func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
      try await base.delete(id, revision: revision, owner: owner)
    }
  }
  private actor ReadGate {
    private var arrived = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func enterAndWait() async {
      arrived = true
      for waiter in entryWaiters { waiter.resume() }
      entryWaiters.removeAll()
      guard !released else { return }
      await withCheckedContinuation { releaseWaiters.append($0) }
    }
    func waitForEntry() async {
      guard !arrived else { return }
      await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() {
      released = true
      for waiter in releaseWaiters { waiter.resume() }
      releaseWaiters.removeAll()
    }
  }
  @Test func localCopyResultsAreVisibleWithoutTurningSaveFailureIntoReadFailure() async throws {
    let source = UnsentPost(
      id: "SYNTHETIC-copy", kind: .draft, content: .text("SYNTHETIC copy"), authorID: "100001")
    let system = try await UnsentTestSystem.make(rows: [.draft: [source]])
    defer { system.close() }
    let model = try model(system)
    await model.load()
    let saved = try #require(
      await model.saveLocalCopy(
        content: source.content, source: source, kind: .draft, date: Date()))
    #expect(model.localCopyResult?.saved == true && !model.failed)
    let firstNotice = model.localCopyResult?.id
    var newer = saved
    newer.text = "SYNTHETIC newer revision"
    let changed = UnsentPublication(
      owner: system.owner, draftID: saved.id,
      operation: .editDraft(source.id), content: .text(newer.text), baselineIDs: nil,
      auxiliary: true, targets: [source])
    _ = try await system.journal.stage(changed, draft: newer, owner: system.owner)
    #expect(
      await model.saveLocalCopy(
        content: .text("SYNTHETIC stale revision"),
        source: source, kind: .draft, date: Date(), existing: saved) == nil)
    #expect(model.localCopyResult?.saved == false)
    #expect(model.localCopyResult?.id != firstNotice)
    #expect(model.loaded && !model.failed && model.xDrafts == [source])
    #expect(await system.transport.counts().writes == 0)
    model.stop()
    #expect(model.localCopyResult == nil)
  }

  @Test func localCopyDoesNotClearAnExistingReadFailure() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let model = try model(system)
    await system.transport.setAfterRead { throw URLError(.notConnectedToInternet) }
    await model.load()
    #expect(model.failed)
    #expect(
      await model.saveLocalCopy(
        content: .text("SYNTHETIC independent copy"),
        source: nil, kind: .draft, date: Date()) != nil)
    #expect(model.failed && model.localCopyResult?.saved == true)
  }

  @Test func scheduledPresentationSortsEvenWhenTheSourceReturnsReverseOrder() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let source = UnorderedPosts([
      UnsentPost(
        id: "later", kind: .scheduled, content: .text("Later"), executeAtSeconds: 1_800_007_200),
      UnsentPost(
        id: "earlier", kind: .scheduled, content: .text("Earlier"), executeAtSeconds: 1_800_003_600),
    ])
    let coordinator = UnsentCoordinator(
      service: source, drafts: system.drafts, journal: system.journal)
    let model = UnsentPostsModel(
      owner: system.owner, coordinator: coordinator, drafts: system.drafts,
      journal: system.journal, publisher: try system.publisher())
    await model.load()
    #expect(model.scheduled.map(\.id) == ["earlier", "later"])
  }
  @Test(arguments: UnsentKind.allCases)
  func unchangedRemoteObjectsDoNotWriteOrCreateALocalCarrier(_ kind: UnsentKind) async throws {
    let source = UnsentPost(
      id: "SYNTHETIC-source", kind: kind, content: .text("SYNTHETIC kept"),
      executeAtSeconds: kind == .scheduled ? 1_800_003_600 : nil,
      state: kind == .scheduled ? .scheduled : nil, authorID: "100001")
    let system = try await UnsentTestSystem.make(rows: [kind: [source]])
    defer { system.close() }
    let model = try model(system)
    #expect(await model.save(content: source.content, source: source, at: source.executeAt) == nil)
    #expect(await system.transport.counts().writes == 0)
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.isEmpty)
  }
  @Test func schedulePickerRangeAndSubmissionShareTheEighteenMonthLimit() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    let now = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 12)))
    let upper = try #require(
      calendar.date(from: DateComponents(year: 2027, month: 7, day: 15, hour: 12)))
    let range = ScheduleTime.range(now: now, calendar: calendar)
    #expect(range.lowerBound == now && range.upperBound == upper)
    #expect(!range.contains(now.addingTimeInterval(-60)))
    #expect(throws: ScheduleTimeError.self) {
      try ScheduleTime.seconds(upper.addingTimeInterval(1), now: now, calendar: calendar)
    }
  }
  @Test func composerScheduleCreatesOnlyAScheduledObjectAndNeverAnImmediatePost() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let remote = try model(system)
    let composer = ComposerModel(
      owner: system.owner, drafts: system.drafts, attachments: AttachmentStore(root: system.root),
      publishing: try system.publisher())
    composer.text = "SYNTHETIC scheduled note"
    composer.setScheduling(true, now: UnsentTestSystem.now)
    let date = try #require(composer.scheduleDate)
    #expect(composer.primaryAction == .schedule(date) && !composer.canPost)
    #expect(await composer.moveToX(using: remote, at: date))
    #expect(remote.scheduled.count == 1 && remote.xDrafts.isEmpty)
    #expect(remote.scheduled.first?.content.text == "SYNTHETIC scheduled note")
    #expect(remote.scheduled.first?.executeAt == date)
    let result = try #require(remote.last)
    #expect(
      PostResultNotice(unsent: result, owner: system.owner, tab: .home)?.kind == .scheduled(date))
    let writes = await system.transport.requests.filter { $0.httpMethod == "POST" }.map {
      $0.url?.lastPathComponent
    }
    #expect(writes == ["CreateScheduledTweet"])
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.isEmpty)
  }

  private func model(_ system: UnsentTestSystem) throws -> UnsentPostsModel {
    UnsentPostsModel(
      owner: system.owner, coordinator: system.coordinator(), drafts: system.drafts,
      journal: system.journal, publisher: try system.publisher())
  }
  @Test func sourcesKeepRemoteIdentityAndLocalCopiesSeparateAndMoveOnlyAfterConfirmation()
    async throws
  {
    let original = UnsentPost(
      id: "SYNTHETIC-existing", kind: .draft, content: .text("SYNTHETIC old"), authorID: "100001")
    let system = try await UnsentTestSystem.make(rows: [.draft: [original]])
    defer { system.close() }
    let model = try model(system)
    let draft = try await system.draft()
    await model.load()
    // The write reaches X but its answer is lost.
    await system.transport.setFault(.timeout)
    #expect(model.xDrafts == [original] && model.localCopies.isEmpty)
    let unknown = try #require(await model.move(draft))
    #expect(unknown.outcome == .unknown && model.last?.dispatched == true)
    #expect(PostResultNotice(unsent: unknown, owner: system.owner, tab: .home) == nil)
    #expect(
      try await system.drafts.drafts(owner: system.owner).drafts.contains { $0.id == draft.id })
    await system.transport.setFault(.none)
    await model.reconcile(unknown)
    #expect(model.last?.outcome == .confirmed && model.xDrafts.count == 2)
    let confirmed = try #require(model.last)
    #expect(PostResultNotice(unsent: confirmed, owner: system.owner, tab: .home)?.kind == .xDraft)
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.isEmpty)
    #expect(await system.transport.counts().writes == 1)
  }
  /// A confirmed write updates the loaded lists in place; no list read follows it, so a read
  /// failure elsewhere cannot surface as this write's.
  @Test func confirmedMoveUpdatesTheListsWithoutReadingThem() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let model = try model(system)
    let draft = try await system.draft()
    // The lists are loaded first: only loaded lists are updated in place. (An unloaded model
    // reads X after any write, confirmed or not.)
    await model.load()
    #expect(!model.failed && model.xDrafts.isEmpty)
    // Any read from here on fails; the move must not perform one.
    let reads = await system.transport.counts().reads
    await system.transport.setAfterRead { throw URLError(.cannotConnectToHost) }
    let result = try #require(await model.move(draft))
    #expect(result.outcome == .confirmed && model.last == result)
    #expect(!model.failed && !model.actionFailed && !model.busy)
    #expect(model.xDrafts.count == 1)
    let counts = await system.transport.counts()
    #expect(counts.writes == 1 && counts.reads == reads)
    await system.transport.setAfterRead {}
    await model.load()
    #expect(!model.failed && !model.actionFailed && model.xDrafts.count == 1)
  }
  @Test func completeRemoteIntentRemainsInReadyLocalCopyAndUnknownTaskAcrossColdModel() async throws
  {
    let system = try await UnsentTestSystem.make(.timeout)
    defer { system.close() }
    let model = try model(system)
    let content = UnsentContent.text(
      "SYNTHETIC first", madeWithAI: true, paidPartnership: true, thread: ["SYNTHETIC next"])
    let local = try #require(
      await model.saveLocalCopy(content: content, source: nil, kind: .draft, date: Date()))
    #expect(
      local.unsent?.phase == .ready && local.unsent?.content == content
        && model.localCopies.count == 1)
    let unknown = try #require(
      await model.save(content: content, source: nil, at: nil, local: local))
    #expect(unknown.outcome == .unknown && unknown.receipt?.content == content)
    await system.transport.setFault(.readFailure)
    let cold = try self.model(system)
    await cold.load(recover: true)
    #expect(cold.localCopies.first?.unsent?.content == content)
    #expect(cold.tasks.first?.dispatched == true && cold.tasks.first?.outcome == .unknown)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test func reopenedSourceLocalCopyKeepsReplyTargetAndEditedBodyInItsCarrier() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let model = try model(system)
    let content = UnsentContent.text(
      "SYNTHETIC reply", replyTo: "SYNTHETIC-parent", madeWithAI: true)
    let source = UnsentPost(
      id: "SYNTHETIC-source", kind: .draft, content: content, authorID: system.owner.id.userID)
    let saved = try #require(
      await model.saveLocalCopy(content: content, source: source, kind: .draft, date: Date()))
    #expect(
      saved.target == .reply(PostIdentity(postID: "SYNTHETIC-parent")) && saved.options.madeWithAI)
    var edited = content
    edited.fields["status"] = .string("SYNTHETIC edited reply")
    let updated = try #require(
      await model.saveLocalCopy(
        content: edited, source: source, kind: .draft, date: Date(), existing: saved))
    #expect(
      updated.id == saved.id && updated.text == "SYNTHETIC edited reply"
        && updated.unsent?.content == edited)
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.first == updated)
    #expect(await system.transport.counts().writes == 0)
  }
  @Test func unreadAndFailedSourcesDoNotBecomeAnEmptyRemoteList() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let model = try model(system)
    #expect(!model.loaded && model.xDrafts.isEmpty && model.scheduled.isEmpty)
    await model.load()
    #expect(model.loaded && !model.failed && !model.loading)
    model.stop()
    #expect(!model.loaded)
    let cold = try self.model(system)
    await system.transport.setAfterRead { throw URLError(.notConnectedToInternet) }
    await cold.load()
    #expect(cold.failed && !cold.loaded && !cold.loading)
  }

  @Test func stoppedSessionCannotReloadOrReinstallItsLists() async throws {
    let original = UnsentPost(
      id: "SYNTHETIC-existing", kind: .draft, content: .text("SYNTHETIC old"), authorID: "100001")
    let system = try await UnsentTestSystem.make(rows: [.draft: [original]])
    defer { system.close() }
    let model = try model(system)
    await model.load()
    #expect(model.xDrafts == [original])
    model.stop()
    await model.load()
    #expect(
      model.xDrafts.isEmpty && model.scheduled.isEmpty && model.tasks.isEmpty && !model.loading)
    #expect(await model.move(try await system.draft()) == nil)
  }
  @Test func lateOldSessionWriteCannotInstallAnAcknowledgementOrDeleteItsLocalDraft() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let draft = try await system.draft()
    let coordinator = system.coordinator()
    await system.transport.setAfterWrite { try? await system.accounts.remove(system.owner.id) }
    let result = try await coordinator.perform(
      draft, operation: .createDraft, content: .text(draft.text), owner: system.owner)
    #expect(result.dispatched && result.outcome == .unknown)
    #expect(result.receipt?.remoteID == nil)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test func timeConversionUsesSelectedDayOffsetAndSystemDSTResolution() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let winter = try #require(
      calendar.date(from: DateComponents(year: 2027, month: 1, day: 10, hour: 12)))
    let summer = try #require(
      calendar.date(from: DateComponents(year: 2027, month: 7, day: 10, hour: 12)))
    #expect(
      ScheduleTime.zoneDescription(for: winter, timeZone: zone, locale: Locale(identifier: "en_US"))
        .contains("−05:00"))
    #expect(
      ScheduleTime.zoneDescription(for: summer, timeZone: zone, locale: Locale(identifier: "en_US"))
        .contains("−04:00"))
    let quarter = try #require(TimeZone(identifier: "Asia/Kathmandu"))
    #expect(ScheduleTime.zoneDescription(for: summer, timeZone: quarter).contains("+05:45"))
    let now = try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: 1)))
    for components in [
      DateComponents(year: 2027, month: 3, day: 14, hour: 2, minute: 30),
      DateComponents(year: 2027, month: 11, day: 7, hour: 1, minute: 30),
    ] {
      let actual = try #require(calendar.date(from: components))
      #expect(
        try ScheduleTime.seconds(actual, now: now, calendar: calendar)
          == Int64(actual.timeIntervalSince1970))
      let offset = zone.secondsFromGMT(for: actual)
      #expect(offset == -14400 || offset == -18000)
    }
    #expect(throws: ScheduleTimeError.self) { try ScheduleTime.seconds(now, now: now) }
    #expect(throws: ScheduleTimeError.self) {
      try ScheduleTime.seconds(now.addingTimeInterval(60), now: now.addingTimeInterval(61))
    }
  }

  @Test func refreshPreservesFirstDuplicateMatchKnownContentConfirmedIntentAndScheduledOrder()
    async throws
  {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let firstSavedAt = Date(timeIntervalSince1970: 100)
    let secondSavedAt = Date(timeIntervalSince1970: 200)
    let source = ScriptedPosts([
      .draft: [
        [
          UnsentPost(
            id: "dup", kind: .draft, content: .text("First", madeWithAI: true), authorID: "100001",
            savedAt: firstSavedAt),
          UnsentPost(
            id: "dup", kind: .draft, content: .text("Second", paidPartnership: true),
            authorID: "100001", savedAt: secondSavedAt),
        ],
        [
          UnsentPost(
            id: "dup", kind: .draft, content: UnsentContent(fields: ["status": .string("Partial")]),
            authorID: "100001", savedAt: nil)
        ],
      ],
      .scheduled: [
        [
          UnsentPost(
            id: "nil-time", kind: .scheduled, content: .text("Nil time", madeWithAI: true),
            executeAtSeconds: nil),
          UnsentPost(
            id: "tie-b", kind: .scheduled, content: .text("Tie B first", paidPartnership: true),
            executeAtSeconds: 1_800_003_600),
          UnsentPost(
            id: "tie-b", kind: .scheduled, content: .text("Tie B second", madeWithAI: true),
            executeAtSeconds: 1_800_003_600),
          UnsentPost(
            id: "tie-a", kind: .scheduled, content: .text("Tie A"), executeAtSeconds: 1_800_003_600),
        ],
        [
          UnsentPost(
            id: "nil-time", kind: .scheduled,
            content: UnsentContent(fields: ["status": .string("Nil partial")]),
            executeAtSeconds: nil),
          UnsentPost(
            id: "tie-b", kind: .scheduled,
            content: UnsentContent(fields: ["status": .string("Tie B partial")]),
            executeAtSeconds: 1_800_003_600),
          UnsentPost(
            id: "tie-a", kind: .scheduled,
            content: UnsentContent(fields: ["status": .string("Tie A partial")]),
            executeAtSeconds: 1_800_003_600),
        ],
      ],
    ])
    let coordinator = UnsentCoordinator(
      service: source, drafts: system.drafts, journal: system.journal)
    let model = UnsentPostsModel(
      owner: system.owner, coordinator: coordinator, drafts: system.drafts,
      journal: system.journal, publisher: try system.publisher())
    await model.load()
    #expect(model.scheduled.map(\.id) == ["tie-a", "tie-b", "tie-b", "nil-time"])
    await model.load()
    #expect(model.xDrafts.count == 1)
    #expect(model.xDrafts[0].content.madeWithAI && !model.xDrafts[0].content.paidPartnership)
    #expect(model.xDrafts[0].savedAt == firstSavedAt)
    #expect(model.scheduled.map(\.id) == ["tie-a", "tie-b", "nil-time"])
    #expect(model.scheduled[1].content.paidPartnership && !model.scheduled[1].content.madeWithAI)
    #expect(model.scheduled[2].content.madeWithAI)

    let editedSource = UnsentPost(
      id: "SYNTHETIC-edit", kind: .draft, content: .text("Before", madeWithAI: true),
      authorID: "100001")
    let editedContent = UnsentContent.text("After", paidPartnership: true)
    let editService = ScriptedPosts([
      .draft: [
        [
          UnsentPost(
            id: "SYNTHETIC-edit", kind: .draft,
            content: UnsentContent(fields: ["status": .string("After")]), authorID: "100001")
        ]
      ],
      .scheduled: [[]],
    ])
    let coldCoordinator = UnsentCoordinator(
      service: editService, drafts: system.drafts, journal: system.journal)
    let coldModel = UnsentPostsModel(
      owner: system.owner, coordinator: coldCoordinator, drafts: system.drafts,
      journal: system.journal, publisher: try system.publisher())
    let saved = try #require(
      await coldModel.save(content: editedContent, source: editedSource, at: nil))
    #expect(saved.outcome == .confirmed)
    #expect(
      coldModel.xDrafts.first?.content.paidPartnership == true
        && coldModel.xDrafts.first?.content.madeWithAI == false)
  }

  @Test func recoverLoadReusesUnchangedSameStoreAndRereadsAfterReconciliation() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let plain = try await system.draft("SYNTHETIC plain")
    let writer = try model(system)
    let readyCopy = try #require(
      await writer.saveLocalCopy(
        content: .text("SYNTHETIC ready copy"), source: nil, kind: .draft, date: Date()))
    let restored = try await system.coordinator().restore(
      owner: system.owner, matching: system.drafts)
    #expect(restored.tasks.isEmpty)
    #expect(Set(restored.unchangedDrafts?.map(\.id) ?? []) == [plain.id, readyCopy.id])

    let cold = try model(system)
    await cold.load(recover: true)
    #expect(cold.loaded && !cold.failed && cold.localCopies.map(\.id) == [readyCopy.id])

    await system.transport.setFault(.timeout)
    let unknown = try #require(
      await cold.save(
        content: .text("SYNTHETIC reconciled copy"), source: nil, at: nil, local: readyCopy))
    #expect(unknown.outcome == .unknown)
    await system.transport.setFault(.none)

    let afterRecovery = try model(system)
    await afterRecovery.load(recover: true)
    #expect(afterRecovery.loaded && !afterRecovery.failed)
    #expect(afterRecovery.tasks.first?.outcome == .confirmed)
    #expect(afterRecovery.localCopies.isEmpty)
    #expect(afterRecovery.xDrafts.count == 1)
  }

  @Test func recoverLoadNeverReusesSnapshotsAcrossWrappedOrDifferentDraftStores() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let other = try await UnsentTestSystem.make()
    defer { other.close() }
    let primaryWriter = try model(system)
    _ = try #require(
      await primaryWriter.saveLocalCopy(
        content: .text("SYNTHETIC primary"), source: nil, kind: .draft, date: Date()))
    let otherWriter = try model(other)
    let otherCopy = try #require(
      await otherWriter.saveLocalCopy(
        content: .text("SYNTHETIC other"), source: nil, kind: .draft, date: Date()))

    let coordinator = system.coordinator()
    #expect(
      try await coordinator.restore(owner: system.owner, matching: other.drafts).unchangedDrafts
        == nil)
    let wrapped = WrappingDraftStore(system.drafts, overrideDrafts: [otherCopy])
    #expect(
      try await coordinator.restore(owner: system.owner, matching: wrapped).unchangedDrafts == nil)
    #expect(await wrapped.reads == 0)

    let wrappedModel = UnsentPostsModel(
      owner: system.owner, coordinator: coordinator, drafts: wrapped,
      journal: system.journal, publisher: try system.publisher())
    await wrappedModel.load(recover: true)
    #expect(await wrapped.reads == 1)
    #expect(wrappedModel.loaded && !wrappedModel.failed)
    #expect(wrappedModel.localCopies.map(\.id) == [otherCopy.id])

    let differentStoreModel = UnsentPostsModel(
      owner: system.owner, coordinator: coordinator, drafts: other.drafts,
      journal: system.journal, publisher: try system.publisher())
    await differentStoreModel.load(recover: true)
    #expect(differentStoreModel.loaded && !differentStoreModel.failed)
    #expect(differentStoreModel.localCopies.map(\.id) == [otherCopy.id])
  }

  @Test func staleInFlightRefreshCannotOverwriteNewerWriteAndRespectsCancellation() async throws {
    let original = UnsentPost(
      id: "SYNTHETIC-existing", kind: .draft, content: .text("SYNTHETIC old"), authorID: "100001")
    let system = try await UnsentTestSystem.make(rows: [.draft: [original]])
    defer { system.close() }
    let model = try model(system)
    await model.load()
    #expect(model.loaded && model.xDrafts == [original])

    let draft = try await system.draft("SYNTHETIC newer write")
    let writeGate = ReadGate()
    await system.transport.setAfterRead { await writeGate.enterAndWait() }
    let staleLoad = Task { await model.load() }
    await writeGate.waitForEntry()
    #expect(model.loading)
    let moved = try #require(await model.move(draft))
    #expect(moved.outcome == .confirmed && model.xDrafts.count == 2 && !model.loading)
    await writeGate.release()
    await staleLoad.value
    #expect(model.xDrafts.count == 2 && !model.loading && !model.failed)

    let cancelGate = ReadGate()
    await system.transport.setAfterRead { await cancelGate.enterAndWait() }
    let cold = try self.model(system)
    let cancelledLoad = Task { await cold.load() }
    await cancelGate.waitForEntry()
    #expect(cold.loading)
    cancelledLoad.cancel()
    await cancelGate.release()
    await cancelledLoad.value
    #expect(!cold.loading && !cold.failed && !cold.loaded && cold.xDrafts.isEmpty)
  }
}
