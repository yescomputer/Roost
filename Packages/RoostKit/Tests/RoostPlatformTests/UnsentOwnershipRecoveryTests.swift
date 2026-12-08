import CryptoKit
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostUI
import Synchronization
import Testing

actor UnsentBoundaryLatch {
  private var entered = false
  private var released = false
  private var observers: [CheckedContinuation<Void, Never>] = []
  private var pending: [CheckedContinuation<Void, Never>] = []
  func enter() async {
    entered = true
    for observer in observers { observer.resume() }
    observers = []
    if !released { await withCheckedContinuation { pending.append($0) } }
  }
  func wait() async {
    if !entered { await withCheckedContinuation { observers.append($0) } }
  }
  func release() {
    released = true
    for continuation in pending { continuation.resume() }
    pending = []
  }
}

@MainActor @Suite(.serialized) struct UnsentOwnershipRecoveryTests {
  private func model(
    _ s: UnsentTestSystem, owner: AccountRef? = nil,
    coordinator: UnsentCoordinator? = nil
  ) throws -> UnsentPostsModel {
    UnsentPostsModel(
      owner: owner ?? s.owner, coordinator: try coordinator ?? s.sourceCoordinator(),
      drafts: s.drafts, journal: s.journal, publisher: try s.publisher())
  }
  private func row(
    _ id: String = "SYNTHETIC-source", kind: UnsentKind = .draft,
    content: UnsentContent = .text("SYNTHETIC body")
  ) -> UnsentPost {
    UnsentPost(
      id: id, kind: kind, content: content,
      executeAtSeconds: kind == .scheduled ? UnsentTestSystem.seconds : nil,
      state: kind == .scheduled ? .scheduled : nil, authorID: kind == .draft ? "100001" : nil)
  }

  @Test func checkedNoCreationUnlocksTheOpenComposerWithoutResending() async throws {
    let s = try await UnsentTestSystem.make(.timeout)
    defer { s.close() }
    let m = try model(s)
    let d = try await s.draft()
    let composer = ComposerModel(
      owner: s.owner, draft: d, drafts: s.drafts,
      attachments: AttachmentStore(root: s.root))
    composer.applyUnsent(try #require(await m.move(d)))
    #expect(composer.mediaIntentLocked)
    await s.transport.setFault(.none)
    await s.transport.replace(.draft, [])
    await m.reconcile(try #require(m.last))
    composer.applyUnsent(try #require(m.last))
    await m.acknowledge(try #require(m.last))
    composer.applyUnsent(try #require(m.last))
    #expect(!composer.mediaIntentLocked && composer.draft.unsent?.phase == .ready)
    composer.text = "SYNTHETIC edited after checking"
    #expect(composer.text == "SYNTHETIC edited after checking")
    #expect(await s.transport.counts().writes == 1)
  }

  @Test(arguments: ["move", "save", "delete", "delete-failure", "publish", "reconcile", "cleanup"])
  func stopDiscardsEveryLateMutationResult(_ action: String) async throws {
    let source = row()
    let s = try await UnsentTestSystem.make(
      action == "delete-failure" ? .refusal : .none, rows: [.draft: [source]])
    defer { s.close() }
    let m = try model(s)
    let d = try await s.draft()
    var previous: UnsentTaskSnapshot?
    if action == "reconcile" {
      await s.transport.setFault(.timeout)
      previous = await m.move(d)
      await s.transport.setFault(.none)
    } else if action == "cleanup" {
      await s.transport.setCleanupFault(.refusal)
      previous = await m.publish(source)
      await s.transport.setCleanupFault(.none)
    }
    let latch = UnsentBoundaryLatch()
    if action == "reconcile" || action == "cleanup" {
      await s.transport.setAfterRead { await latch.enter() }
    } else {
      await s.transport.setAfterWrite { await latch.enter() }
    }
    let saved = previous
    let work = Task { @MainActor in
      switch action {
      case "move": _ = await m.move(d)
      case "save": _ = await m.save(content: .text("SYNTHETIC save"), source: nil, at: nil)
      case "delete", "delete-failure": await m.delete([source])
      case "publish": _ = await m.publish(source)
      case "reconcile": await m.reconcile(try #require(saved))
      default: await m.retryCleanup(try #require(saved))
      }
    }
    await latch.wait()
    m.stop()
    await latch.release()
    try await work.value
    #expect(m.last == nil && m.tasks.isEmpty && m.localCopies.isEmpty)
    #expect(m.xDrafts.isEmpty && m.scheduled.isEmpty && !m.failed && !m.loading && !m.busy)
  }

  @Test(arguments: [false, true])
  func stopDiscardsLateReadSuccessAndFailure(_ fails: Bool) async throws {
    let s = try await UnsentTestSystem.make(rows: [.draft: [row()]])
    defer { s.close() }
    let m = try model(s)
    let latch = UnsentBoundaryLatch()
    await s.transport.setAfterRead {
      await latch.enter()
      if fails { throw URLError(.notConnectedToInternet) }
    }
    let work = Task { await m.load(recover: true) }
    await latch.wait()
    m.stop()
    await latch.release()
    await work.value
    #expect(m.last == nil && m.xDrafts.isEmpty && m.tasks.isEmpty && !m.failed && !m.loading)
  }

  @Test(arguments: [false, true])
  func cancellingCurrentListReadClearsOnlyItsLoadingTicket(_ fails: Bool) async throws {
    let s = try await UnsentTestSystem.make(rows: [.draft: [row()]])
    defer { s.close() }
    let m = try model(s)
    let latch = UnsentBoundaryLatch()
    await s.transport.setAfterRead {
      await latch.enter()
      if fails { throw URLError(.notConnectedToInternet) }
    }
    let work = Task { await m.load() }
    await latch.wait()
    #expect(m.loading)
    work.cancel()
    await latch.release()
    await work.value
    #expect(!m.loading && !m.failed && !m.busy)
    #expect(m.xDrafts.isEmpty && m.scheduled.isEmpty)
    await s.transport.setAfterRead {}
    await m.load()
    #expect(!m.loading && !m.failed && m.xDrafts == [row()])
  }

  @Test func cancelledOldReadCannotClearTheNewReadLoading() async throws {
    let s = try await UnsentTestSystem.make(rows: [.draft: [row()]])
    defer { s.close() }
    let m = try model(s)
    let oldGate = UnsentBoundaryLatch()
    await s.transport.setAfterRead { await oldGate.enter() }
    let old = Task { await m.load() }
    await oldGate.wait()
    old.cancel()
    let currentGate = UnsentBoundaryLatch()
    await s.transport.setAfterRead { await currentGate.enter() }
    let current = Task { await m.load() }
    await currentGate.wait()
    await oldGate.release()
    await old.value
    #expect(m.loading && !m.failed && m.xDrafts.isEmpty)
    await currentGate.release()
    await current.value
    #expect(!m.loading && !m.failed && m.xDrafts == [row()])
  }

  @Test func writeTakingOwnershipClearsSupersededReadLoadingOnPreflightFailure() async throws {
    let s = try await UnsentTestSystem.make(rows: [.draft: [row()]])
    defer { s.close() }
    let m = try model(s)
    let latch = UnsentBoundaryLatch()
    await s.transport.setAfterRead { await latch.enter() }
    let load = Task { await m.load() }
    await latch.wait()
    #expect(m.loading)
    var draft = Draft(owner: s.owner.id, target: .newPost, text: "SYNTHETIC unsupported poll")
    draft.poll = DraftPoll(
      choices: [.init(label: "One"), .init(label: "Two")], durationMinutes: 60)
    let saved = try await s.drafts.save(draft, owner: s.owner)
    let result = await m.move(saved)
    #expect(result?.dispatched == false && m.last == result)
    #expect(!m.loading && !m.busy && m.actionFailed && !m.failed)
    load.cancel()
    await latch.release()
    await load.value
    #expect(!m.loading && !m.busy && m.actionFailed && !m.failed && m.last == result)
    let counts = await s.transport.counts()
    #expect(m.xDrafts.isEmpty && counts.writes == 0)
  }

  @Test func newSessionDoesNotInheritOldMemoryTasksButReconcilesDurableUnknown() async throws {
    let s = try await UnsentTestSystem.make(.refusal)
    defer { s.close() }
    let c = s.coordinator()
    _ = try await c.perform(
      try await s.draft("SYNTHETIC refused"), operation: .createDraft,
      content: .text("SYNTHETIC refused"), owner: s.owner)
    await s.transport.setFault(.timeout)
    let pending = try await c.perform(
      try await s.draft(), operation: .createDraft,
      content: .text("SYNTHETIC new body"), baseline: [], owner: s.owner)
    let owner = try await s.loginAgain()
    #expect(owner.sessionGeneration > s.owner.sessionGeneration)
    #expect(await c.snapshots(owner: owner).isEmpty)
    await s.transport.setFault(.none)
    let m = try model(s, owner: owner, coordinator: c)
    await m.load(recover: true)
    #expect(!m.failed && m.tasks.count == 1 && m.tasks.first?.id == pending.id)
    #expect(m.tasks.first?.outcome == .confirmed)
    #expect(await s.transport.counts().writes == 2)
  }

  @Test func partialListKeepsKnownIntentAndRemainsUnwritableUntilCompleteRead() async throws {
    let content = UnsentContent.text(
      "SYNTHETIC kept", madeWithAI: true, paidPartnership: true,
      thread: ["SYNTHETIC child"])
    let s = try await UnsentTestSystem.make(rows: [.draft: [row(content: content)]])
    defer { s.close() }
    let m = try model(s)
    await m.load()
    await s.transport.replace(
      .draft, [row(content: UnsentContent(fields: ["media_ids": .array([])]))])
    await m.load()
    let partial = try #require(m.xDrafts.first)
    #expect(
      partial.content.text == content.text && partial.content.madeWithAI
        && partial.content.paidPartnership)
    #expect(partial.content.thread == content.thread && !partial.content.isRestorable)
    #expect(UnsentEligibility.content(partial.content, scheduled: false) == .incomplete)
    await s.transport.replace(
      .draft,
      [row(content: .text("SYNTHETIC complete changed", madeWithAI: true, paidPartnership: true))])
    await m.load()
    #expect(
      m.xDrafts.first?.content
        == .text("SYNTHETIC complete changed", madeWithAI: true, paidPartnership: true))
    #expect(await s.transport.counts().writes == 0)
  }

  @Test func coldDiskCoordinatorUsesLiveReadWithoutReplayingTheWrite() async throws {
    let s = try await UnsentTestSystem.make(.timeout, disk: true)
    defer { s.close() }
    let pending = try await s.coordinator().perform(
      try await s.draft(), operation: .createDraft,
      content: .text("SYNTHETIC new body"), baseline: [], owner: s.owner)
    #expect(pending.outcome == .unknown)
    await s.transport.setFault(.none)
    let cold = try await s.coldRestart()
    let recovered = try await cold.coordinator().restore(owner: cold.owner)
    #expect(recovered.first?.outcome == .confirmed && recovered.first?.id == pending.id)
    #expect(try await cold.drafts.drafts(owner: cold.owner).drafts.isEmpty)
    #expect(await s.transport.counts().writes == 1)
    #expect(
      FileManager.default.fileExists(atPath: s.root.appendingPathComponent("database.store").path))
  }

  @Test func stopDiscardsLateAcknowledgementAfterDurableUnlock() async throws {
    let s = try await UnsentTestSystem.make(.timeout)
    defer { s.close() }
    let boundary = UnsentFaultJournal(s.journal, .none)
    let m = try model(s, coordinator: s.coordinator(journal: boundary))
    let pending = try #require(await m.move(try await s.draft()))
    await s.transport.setFault(.none)
    await s.transport.replace(.draft, [])
    await m.reconcile(pending)
    let checked = try #require(m.last)
    let latch = UnsentBoundaryLatch()
    await boundary.setBeforeRelease { await latch.enter() }
    let work = Task { await m.acknowledge(checked) }
    await latch.wait()
    m.stop()
    await latch.release()
    await work.value
    #expect(m.last == nil && m.tasks.isEmpty && !m.failed && !m.busy)
    #expect(try await s.drafts.drafts(owner: s.owner).drafts.first?.unsent?.locksSending == false)
    #expect(await s.transport.counts().writes == 1)
  }

  @Test func missingDisclosureOnOtherwiseCompleteRowKeepsKnownDeclarationAsUnknown() async throws {
    let full = row(content: .text("SYNTHETIC declaration", madeWithAI: true))
    let s = try await UnsentTestSystem.make(rows: [.draft: [full]])
    defer { s.close() }
    let m = try model(s)
    await m.load()
    await s.transport.replace(.draft, [row(content: .text("SYNTHETIC declaration"))])
    await m.load()
    let partial = try #require(m.xDrafts.first)
    #expect(partial.content.madeWithAI && partial.content.text == full.content.text)
    #expect(!partial.content.isRestorable)
    await s.transport.replace(.draft, [full])
    await m.load()
    #expect(m.xDrafts == [full])
    #expect(await s.transport.counts().writes == 0)
  }

  @Test func confirmedExplicitDisclosureRemovalReplacesTheOldKnownIntent() async throws {
    let source = row(content: .text("SYNTHETIC declaration", madeWithAI: true))
    let s = try await UnsentTestSystem.make(rows: [.draft: [source]])
    defer { s.close() }
    let m = try model(s)
    await m.load()
    let edited = UnsentContent.text("SYNTHETIC declaration")
    let result = try #require(await m.save(content: edited, source: source, at: nil))
    #expect(result.outcome == .confirmed)
    #expect(m.xDrafts.first?.content == edited && m.xDrafts.first?.content.isRestorable == true)
    #expect(await s.transport.counts().writes == 1)
  }

  @Test func assembledDraftListKeepsSameTextAndSimilarRemoteIDIndependent() async throws {
    let remote = row("00000000-0000-4000-8000-000000000014")
    let s = try await UnsentTestSystem.make(rows: [.draft: [remote]])
    defer { s.close() }
    let local = try await s.drafts.save(
      Draft(
        id: UUID(uuidString: remote.id)!, owner: s.owner.id,
        target: .newPost, text: remote.content.text!), owner: s.owner)
    let unsent = try model(s)
    let list = DraftListModel(
      owner: s.owner, store: s.drafts, publishing: try s.publisher(),
      threadStore: ThreadDraftStore(persistence: s.database), unsent: unsent)
    await list.load()
    await unsent.load()
    #expect(list.activities.count == 1 && list.activities.first?.id == local.id)
    #expect(list.unsent?.xDrafts == [remote])
    await unsent.delete([remote])
    await list.load()
    #expect(list.activities.first?.draft == local && unsent.xDrafts.isEmpty)
    #expect(await s.transport.counts().writes == 1)
  }

  @Test func sameRemoteIDAcrossKindsKeepsNavigationAndDeletionSeparate() async throws {
    let remote = row("SYNTHETIC-shared")
    let scheduled = row("SYNTHETIC-shared", kind: .scheduled)
    let s = try await UnsentTestSystem.make(rows: [.draft: [remote], .scheduled: [scheduled]])
    defer { s.close() }
    let m = try model(s)
    await m.load()
    #expect(m.xDrafts == [remote] && m.scheduled == [scheduled])
    await m.delete([remote])
    #expect(m.xDrafts.isEmpty && m.scheduled == [scheduled])
    let copy = try #require(
      await m.saveLocalCopy(
        content: scheduled.content, source: scheduled,
        kind: .scheduled, date: scheduled.executeAt!))
    #expect(copy.unsent?.operation == .editScheduled(scheduled.id, UnsentTestSystem.seconds))
    #expect(await s.transport.counts().writes == 1)
  }

  @Test(arguments: [false, true], [false, true])
  func publicSourcePublishProgressFailureOrCancellationLeavesNoDispatchOrClaim(
    _ cancel: Bool, _ afterClaim: Bool
  )
    async throws
  {
    let source = row()
    let s = try await UnsentTestSystem.make(rows: [.draft: [source]])
    defer { s.close() }
    let draft = try await s.drafts.save(
      UnsentCoordinator.localDraft(for: source, owner: s.owner),
      owner: s.owner)
    let calls = Mutex(0)
    let c = try s.sourceCoordinator()
    let work = Task {
      try await c.publish(
        source, draft: draft, owner: s.owner,
        progress: { progress in
          if (afterClaim && progress.stage == .publishing && progress.publicationAttempt != nil)
            || (!afterClaim && progress.stage == .preparing)
          {
            calls.withLock { $0 += 1 }
            if cancel {
              unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            } else {
              throw URLError(.notConnectedToInternet)
            }
          }
        })
    }
    let result = try await work.value
    #expect(calls.withLock { $0 } == 1)
    #expect(!result.dispatched && result.draft.unsent?.locksSending != true)
    #expect(try await s.drafts.publication(for: draft.id, owner: s.owner) == nil)
    #expect(await s.transport.counts().writes == 0)
  }

  @Test func sameRemoteIDAcrossAccountsKeepsNavigationAndDeletionSeparate() async throws {
    let first = row("SYNTHETIC-shared")
    let s = try await UnsentTestSystem.make(rows: [.draft: [first]])
    defer { s.close() }
    let secondOwner = try await s.loginAgain(userID: "100002")
    let second = UnsentPost(
      id: first.id, kind: .draft,
      content: .text("SYNTHETIC other account"), authorID: secondOwner.id.userID)
    await s.transport.replaceAccount(secondOwner.id.userID, [.draft: [second]])
    let c = try s.sourceCoordinator()
    let b = try model(s, owner: secondOwner, coordinator: c)
    await b.load()
    #expect(b.xDrafts == [second])
    let copy = try #require(
      await b.saveLocalCopy(
        content: second.content, source: second,
        kind: .draft, date: Date()))
    #expect(copy.owner == secondOwner.id && copy.unsent?.content == second.content)
    try await s.accounts.select(s.owner.id)
    let firstOwner = try #require(
      s.accounts.current?.accounts.first { $0.id == s.owner.id }?.reference)
    let a = try model(s, owner: firstOwner, coordinator: c)
    await a.load()
    #expect(a.xDrafts == [first])
    await a.delete([first])
    #expect(a.xDrafts.isEmpty)
    try await s.accounts.select(secondOwner.id)
    let currentSecond = try #require(
      s.accounts.current?.accounts.first { $0.id == secondOwner.id }?.reference)
    let reopened = try model(s, owner: currentSecond, coordinator: c)
    await reopened.load()
    #expect(reopened.xDrafts == [second])
    #expect(try await s.drafts.drafts(owner: currentSecond).drafts.contains { $0.id == copy.id })
    #expect(await s.transport.counts().writes == 1)
  }

  @Test(arguments: ["poll", "tags", "alt", "warning", "gif", "video"])
  func unsupportedLocalMediaCannotMoveAndDiskReopenKeepsEveryIntent(_ kind: String) async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    var draft = Draft(
      owner: s.owner.id, target: .newPost, text: "SYNTHETIC preserved intent",
      options: .init(madeWithAI: true, paidPartnership: true))
    switch kind {
    case "tags", "alt", "warning":
      let input = s.root.appendingPathComponent("SYNTHETIC-photo.png")
      try FileManager.default.createDirectory(at: s.root, withIntermediateDirectories: true)
      let image = try #require(
        Data(
          base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
        ))
      try image.write(to: input)
      draft.attachments = [
        try AttachmentStore(root: s.root).importFile(
          from: input, owner: s.owner.id, contentType: "image/png")
      ]
      if kind == "alt" { draft.attachments[0].altText = "SYNTHETIC description" }
      if kind == "warning" { draft.attachments[0].setWarnings([.adultContent]) }
      if kind == "tags" {
        draft.attachments[0].taggedUsers = [
          try #require(
            MediaTaggedUser(
              user: UserIdentity(userID: "SYNTHETIC-person"), name: "SYNTHETIC",
              username: "synthetic"))
        ]
      }
    case "poll":
      draft.options = .default
      draft.poll = DraftPoll(
        choices: [.init(label: "One"), .init(label: "Two")], durationMinutes: 60)
    case "gif":
      let url = try #require(
        URL(string: "https://media3.giphy.com/media/v1.synthetic/SYNTHETIC/giphy.gif"))
      let gif = try #require(
        DraftRemoteGif(
          provider: .giphy, assetID: "SYNTHETIC",
          sourceURL: url, previewURL: url, thumbnailURL: nil,
          originalAltText: "SYNTHETIC description",
          width: 1, height: 1))
      draft.attachments = [DraftAttachment(remoteGif: gif, altText: "SYNTHETIC description")]
    default:
      draft.videoSource = DraftVideoSource(
        post: PostIdentity(postID: "SYNTHETIC-source"),
        author: UserIdentity(userID: "SYNTHETIC-author"), username: "synthetic")
      #expect(draft.videoSource != nil)
    }
    let saved = try await s.drafts.save(draft, owner: s.owner)
    let m = try model(s)
    let composer = ComposerModel(
      owner: s.owner, draft: saved, drafts: s.drafts,
      attachments: AttachmentStore(root: s.root))
    #expect(UnsentEligibility.local(composer.unsentCandidate, scheduled: false) != .supported)
    #expect(await composer.moveToX(using: m, at: nil) == false)
    let cold = try await s.coldRestart()
    let reopened = try #require(try await cold.drafts.drafts(owner: cold.owner).drafts.first)
    #expect(reopened == saved)
    #expect(reopened.attachments == saved.attachments && reopened.poll == saved.poll)
    #expect(reopened.options == saved.options && reopened.videoSource == saved.videoSource)
    if ["tags", "alt", "warning"].contains(kind) {
      let file = try AttachmentStore(root: cold.root).url(
        for: try #require(reopened.attachments.first), owner: cold.owner.id)
      #expect(
        try SHA256.hash(data: Data(contentsOf: file))
          == SHA256.hash(
            data: Data(contentsOf: s.root.appendingPathComponent("SYNTHETIC-photo.png"))))
    }
    #expect(await s.transport.counts().writes == 0)
  }
}
