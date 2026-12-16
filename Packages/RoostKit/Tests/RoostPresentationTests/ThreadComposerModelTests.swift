import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostTestSupport
import RoostText
import Testing

@testable import RoostSynthetic
@testable import RoostUI

#if DEBUG
  @Suite(.timeLimit(.minutes(1))) @MainActor struct ThreadComposerModelTests {
    private struct Fixture {
      let owner: AccountRef
      let drafts: DraftStore
      let threads: ThreadDraftStore
      let model: ThreadComposerModel
      let coordinator: ThreadPublishCoordinator
      let publisher: PublishCoordinator
      let root: URL
    }
    private func setup(mediaPolicy: PostMediaPolicy = .ordinary) async throws -> Fixture {
      let database = try await PersistenceActor.open(inMemory: true)
      let owner = try await installOfflineLogin(userID: "offline-thread", in: database)
      let drafts = DraftStore(persistence: database)
      let threads = ThreadDraftStore(persistence: database)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let posts = try SyntheticThreadPosts(root: root)
      let attachments = AttachmentStore(root: root)
      let publisher = PublishCoordinator(
        drafts: drafts, attachments: attachments,
        uploader: MediaUploader(
          commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(),
          scratch: root.appendingPathComponent("segments")),
        publisher: SyntheticPostPublisher(
          writes: SyntheticWrites(
            directory: root.appendingPathComponent("synthetic-writes-v1", isDirectory: true)),
          threads: posts
        ),
        category: { _, _ in "tweet_image" }, threadDrafts: threads,
        threadMediaPolicy: mediaPolicy)
      let coordinator = ThreadPublishCoordinator(
        threads: threads, drafts: drafts,
        publishing: publisher, verifier: posts, mediaPolicy: mediaPolicy)
      return Fixture(
        owner: owner, drafts: drafts, threads: threads,
        model: ThreadComposerModel(
          owner: owner, threads: threads, drafts: drafts,
          attachments: attachments, coordinator: coordinator, publishingAvailable: true,
          mediaPolicy: mediaPolicy),
        coordinator: coordinator, publisher: publisher, root: root
      )
    }

    @Test func closingEmptyThreadRemovesItButKeepsAuthoredAndChangedGroups() async throws {
      let f = try await setup()
      defer { try? FileManager.default.removeItem(at: f.root) }
      await f.model.reload()
      f.model.setText("  \n", for: f.model.group.items[0].id)
      #expect(await f.model.finishEditing())
      let emptyBatch = try await f.drafts.drafts(owner: f.owner)
      #expect(f.model.deleted && emptyBatch.threads.isEmpty)

      let authored = ThreadComposerModel(
        owner: f.owner, threads: f.threads, drafts: f.drafts,
        attachments: AttachmentStore(root: f.root), coordinator: f.coordinator,
        publishingAvailable: true)
      await authored.reload()
      authored.setText("Keep this text", for: authored.group.items[0].id)
      #expect(await authored.finishEditing())
      #expect(!authored.deleted)
      #expect(
        try await f.threads.read(authored.group.id, owner: f.owner).items[0].text
          == "Keep this text")

      let stale = ThreadComposerModel(
        owner: f.owner, threads: f.threads, drafts: f.drafts,
        attachments: AttachmentStore(root: f.root), coordinator: f.coordinator,
        publishingAvailable: true)
      await stale.reload()
      let changed = try await f.threads.save(stale.group, owner: f.owner)
      #expect(!(await stale.finishEditing()) && !stale.deleted)
      #expect(try await f.threads.read(changed.id, owner: f.owner) == changed)
    }

    /// Discarding on close drops only unsaved text: a saved thread keeps its stored parts, and
    /// a thread that was never saved leaves nothing behind.
    @Test func discardingUnsavedTextKeepsTheSavedThread() async throws {
      let f = try await setup()
      defer { try? FileManager.default.removeItem(at: f.root) }
      await f.model.reload()
      let part = f.model.group.items[0].id
      f.model.setText("Saved opening", for: part)
      #expect(f.model.savedIsEmpty && !f.model.isEmpty)
      #expect(await f.model.saveTextChanges())
      #expect(!f.model.savedIsEmpty)
      f.model.setText("An unsaved rewrite", for: part)
      #expect(!f.model.textEdits.isEmpty)
      f.model.discardTextChanges()
      #expect(f.model.textEdits.isEmpty)
      #expect(f.model.text(for: part) == "Saved opening")
      #expect(await f.model.finishEditing() && !f.model.deleted)
      let saved = try await f.threads.read(f.model.group.id, owner: f.owner)
      #expect(saved.items[0].text == "Saved opening")

      let fresh = ThreadComposerModel(
        owner: f.owner, threads: f.threads, drafts: f.drafts,
        attachments: AttachmentStore(root: f.root), coordinator: f.coordinator,
        publishingAvailable: true)
      await fresh.reload()
      fresh.setText("Never saved", for: fresh.group.items[0].id)
      fresh.discardTextChanges()
      await fresh.discardEmptyDraft()
      let threads = try await f.drafts.drafts(owner: f.owner).threads
      #expect(threads.map(\.id) == [f.model.group.id])
    }

    @Test func oneWaitPersistsTheWholeThreadAndCreatesNothingUntilAccepted() async throws {
      let f = try await setup()
      defer { try? FileManager.default.removeItem(at: f.root) }
      let observation = Task { await f.model.observe() }
      defer { observation.cancel() }
      try await waitForObservation { f.model.group.revision != nil && !f.model.busy }
      let ids = f.model.group.items.map(\.id)
      f.model.setText("First part", for: ids[0])
      f.model.setText("Second part", for: ids[1])
      let clock = TestSuspension()
      f.model.sendDelay = SendDelayController(
        owner: f.owner, sleep: { _ in try await clock.wait() })
      f.model.sendDelay.setActive(true)
      f.model.requestStart(after: .five)
      try await waitForObservation { f.model.sendDelay.isWaiting }
      let saved = try await f.threads.read(f.model.group.id, owner: f.owner)
      #expect(saved.items.map(\.text) == ["First part", "Second part"] && saved.confirmed.isEmpty)
      for id in ids { #expect(try await f.drafts.publication(for: id, owner: f.owner) == nil) }
      f.model.sendDelay.sendNow()
      try await waitForObservation { f.model.group.isComplete }
      #expect(f.model.group.confirmed.count == 2)
      #expect(f.model.sendDelay.phase == .idle)
    }

    @Test func inlineTextSavesAllPartsTogetherAndMoveRetainsPendingEdits() async throws {
      let f = try await setup()
      defer { try? FileManager.default.removeItem(at: f.root) }
      await f.model.reload()
      let first = f.model.group.items[0].id
      let second = f.model.group.items[1].id
      f.model.setText("A first inline part.", for: first)
      f.model.setText("A second inline part.", for: second)
      #expect(f.model.canPublish)
      #expect(f.model.group.items[0].text.isEmpty)
      await f.model.move(IndexSet(integer: 1), to: 0)
      #expect(f.model.textEdits.isEmpty)
      let saved = try await f.threads.read(f.model.group.id, owner: f.owner)
      #expect(saved.items.map(\.text) == ["A second inline part.", "A first inline part."])
      f.model.setText("Changed after moving.", for: first)
      #expect(await f.model.saveTextChanges())
      #expect(
        try await f.threads.read(saved.id, owner: f.owner).items[1].text == "Changed after moving.")
    }
    @Test func inlinePublishFlushesChangesBeforeStartingTheGroupAndLocksConfirmedParts()
      async throws
    {
      let f = try await setup()
      defer { try? FileManager.default.removeItem(at: f.root) }
      await f.model.reload()
      for (index, item) in f.model.group.items.enumerated() {
        f.model.setText("Inline part \(index)", for: item.id)
      }
      await f.model.start()
      for await jobs in await f.coordinator.updates(owner: f.owner) {
        if jobs.contains(where: { $0.group.id == f.model.group.id && !$0.phase.isRunning }) {
          break
        }
      }
      await f.model.reload()
      #expect(f.model.group.isComplete)
      let first = f.model.group.items[0]
      f.model.setText("Must stay fixed", for: first.id)
      #expect(f.model.text(for: first.id) == first.text && f.model.textEdits.isEmpty)
    }
    @Test(arguments: [false, true])
    func partEditorUsesOnlyTheExplicitThreadMediaPolicyAndStillCannotPost(enabled: Bool)
      async throws
    {
      let policy =
        enabled
        ? PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 0) : .ordinary
      let f = try await setup(mediaPolicy: policy)
      defer { try? FileManager.default.removeItem(at: f.root) }
      await f.model.reload()
      var group = f.model.group
      for index in group.items.indices {
        group.items[index].text = "A colour note \(index)"
        group.items[index].attachments = [
          DraftAttachment(relativePath: "photo", contentType: "image/png", byteCount: 1),
          DraftAttachment(relativePath: "video", contentType: "video/mp4", byteCount: 1),
        ]
      }
      _ = try await f.threads.save(group, owner: f.owner)
      await f.model.reload()
      let editor = try #require(f.model.editor(for: group.items[0].id))
      #expect(editor.mediaPolicy == policy && editor.isThreadItem)
      #expect(editor.hasUnsupportedAttachments == !enabled)
      #expect(!editor.publishingAvailable && !editor.canPost && !editor.canAddPoll)
      #expect(f.model.canPublish == enabled)
    }

    @Test func activityListRestoresConfirmedPrefixAndUncertainPartWithoutASecondQueue() async throws
    {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let owner = fixture.owner
      let saved = try await fixture.threads.save(
        ThreadDraft(
          owner: owner.id,
          items: [
            Draft(owner: owner.id, target: .newPost, text: "First part"),
            Draft(owner: owner.id, target: .newPost, text: "Second part"),
          ]), owner: owner)
      let grant = try await fixture.threads.begin(saved, owner: owner)
      let first = try #require(try await fixture.threads.prepareNext(grant, owner: owner))
      let receipt = try await fixture.threads.beginPublication(first, grant: grant, owner: owner)
      let post = PostIdentity(postID: "confirmed-first")
      try await fixture.drafts.confirmPublication(receipt, post: post, owner: owner)
      let partial = try await fixture.threads.confirm(
        ThreadPostConfirmation(
          itemID: first.id, post: post, author: UserIdentity(userID: owner.id.userID),
          parent: nil, conversation: post), grant: grant, owner: owner)
      let second = try #require(try await fixture.threads.prepareNext(grant, owner: owner))
      let uncertain = try await fixture.threads.beginPublication(second, grant: grant, owner: owner)
      await fixture.threads.end(grant)
      let list = DraftListModel(
        owner: owner, store: fixture.drafts,
        publishing: fixture.publisher, threadPublishing: fixture.coordinator)
      let observer = Task { await list.observeThreads() }
      defer { observer.cancel() }
      await list.load()
      try await waitForObservation { !list.threadPublications.isEmpty }
      #expect(!list.failed && list.activities.isEmpty && list.currentThreads.count == 1)
      #expect(list.currentThreads.first?.confirmed == partial.confirmed)
      #expect(list.threadPublications.first?.phase == .uncertain(uncertain.attempt))
      #expect(try await fixture.drafts.publication(for: second.id, owner: owner) == uncertain)
      list.stop()
      // A late process update cannot revive a closed list.
      await fixture.coordinator.stop(saved.id, owner: owner)
      observer.cancel()
      await observer.value
      #expect(list.threadPublications.isEmpty && list.currentThreads.isEmpty)
    }

    @Test func partEditorSavesIntoTheWholeGroupAndCannotPostOrAddAPoll() async throws {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let model = fixture.model
      await model.reload()
      #expect(model.group.items.count == 2 && model.canEdit && !model.canPublish)
      let id = model.group.items[0].id
      let editor = try #require(model.editor(for: id))
      #expect(editor.isThreadItem && !editor.publishingAvailable && !editor.canAddPoll)
      editor.text = "A first part."
      #expect(await editor.save())
      #expect(model.group.items[0].text == editor.text && !editor.edited)
      let second = try #require(model.editor(for: model.group.items[1].id))
      second.text = "第二条。"
      #expect(await second.save())
      #expect(model.canPublish)
      #expect(try await fixture.drafts.drafts(owner: fixture.owner).drafts.isEmpty)
      #expect(try await fixture.drafts.drafts(owner: fixture.owner).threads == [model.group])
      await model.add()
      let ids = model.group.items.map(\.id)
      await model.move(IndexSet(integer: 2), to: 1)
      #expect(model.group.items.map(\.id) == [ids[0], ids[2], ids[1]])
      await model.remove(IndexSet(integer: 1))
      #expect(model.group.items.map(\.id) == [ids[0], ids[1]])
      #expect(model.group.items[1].text == "第二条。")
    }

    @Test func staleWindowSaveKeepsEditorTextAndCannotOverwriteSavedThread() async throws {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let model = fixture.model
      await model.reload()
      let editor = try #require(model.editor(for: model.group.items[0].id))
      var external = model.group
      external.items[1].text = "Saved by another window"
      let saved = try await fixture.threads.save(external, owner: fixture.owner)
      editor.text = "Local unsaved text"
      #expect(await editor.save() == false)
      #expect(editor.saveState == .conflict && editor.text == "Local unsaved text" && editor.edited)
      #expect(model.conflict)
      #expect(try await fixture.threads.read(saved.id, owner: fixture.owner) == saved)
      await model.reload()
      #expect(model.group == saved && !model.conflict)
    }

    @Test func filesAndDescriptionsStayWithStablePartAndSourceFileAcrossGroupReorder() async throws
    {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
      let source = fixture.root.appendingPathComponent("source.png")
      let bytes = Data("synthetic-file-source".utf8)
      try bytes.write(to: source)
      let model = fixture.model
      await model.reload()
      let id = model.group.items[1].id
      let editor = try #require(model.editor(for: id))
      await editor.addAttachments([ComposerPickedAttachment(url: source, contentType: "image/png")])
      let attachment = try #require(editor.attachments.first)
      editor.setAltText("A synthetic image.", for: attachment.id)
      #expect(await editor.save())
      await model.move(IndexSet(integer: 1), to: 0)
      #expect(model.group.items[0].id == id)
      let reopened = try await fixture.threads.read(model.group.id, owner: fixture.owner)
      #expect(reopened.items[0].attachments.first?.id == attachment.id)
      #expect(reopened.items[0].attachments.first?.altText == "A synthetic image.")
      #expect(try Data(contentsOf: source) == bytes)
      let store = AttachmentStore(root: fixture.root)
      #expect(try Data(contentsOf: store.url(for: attachment, owner: fixture.owner.id)) == bytes)
    }

    @Test(arguments: [false, true], [false, true])
    func removingAnUnsentPartOrItsAttachmentReclaimsOnlyUnreferencedCopies(
      wholePart: Bool, shared: Bool
    ) async throws {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
      let source = fixture.root.appendingPathComponent("source.png")
      let bytes = Data("synthetic-file-source".utf8)
      try bytes.write(to: source)
      let model = fixture.model
      await model.reload()
      let id = model.group.items[1].id
      let editor = try #require(model.editor(for: id))
      await editor.addAttachments([ComposerPickedAttachment(url: source, contentType: "image/png")])
      #expect(await editor.save())
      let attachment = try #require(model.group.items[1].attachments.first)
      let store = AttachmentStore(root: fixture.root)
      let ownedFile = try store.url(for: attachment, owner: fixture.owner.id)
      let other: Draft?
      if shared {
        other = try await fixture.drafts.save(
          Draft(
            owner: fixture.owner.id, target: .newPost, text: "Another saved draft",
            attachments: [attachment]), owner: fixture.owner)
      } else {
        other = nil
      }
      if wholePart {
        await model.remove(IndexSet(integer: 1))
        #expect(model.group.items.count == 1 && model.group.items[0].id != id)
      } else {
        let reopened = try #require(model.editor(for: id))
        reopened.removeAttachment(attachment.id)
        #expect(await reopened.save())
        #expect(model.group.items[1].attachments.isEmpty)
      }
      #expect(FileManager.default.fileExists(atPath: ownedFile.path) == shared)
      #expect(try Data(contentsOf: source) == bytes)
      if let other {
        #expect(try await fixture.drafts.drafts(owner: fixture.owner).drafts == [other])
        #expect(try Data(contentsOf: ownedFile) == bytes)
      }
    }

    @Test func unknownDeliveryLocksEditingAndKnownAcknowledgementEnablesOnlyConfirmation()
      async throws
    {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let model = fixture.model
      await model.reload()
      for item in model.group.items {
        let editor = try #require(model.editor(for: item.id))
        editor.text = item.id == model.group.items[0].id ? "First" : "Second"
        #expect(await editor.save())
      }
      let saved = model.group
      let grant = try await fixture.threads.begin(saved, owner: fixture.owner)
      let receipt = try await fixture.threads.beginPublication(
        saved.items[0], grant: grant, owner: fixture.owner)
      await fixture.threads.end(grant)
      await model.reload()
      #expect(model.publication?.phase == .uncertain(receipt.attempt))
      #expect(!model.canEdit && !model.canPublish)
      #expect(model.editor(for: saved.items[0].id) == nil)
      try await fixture.drafts.confirmPublication(
        receipt, post: PostIdentity(postID: "synthetic-acknowledged"), owner: fixture.owner)
      await model.reload()
      #expect(
        model.publication?.phase
          == .needsVerification(PostIdentity(postID: "synthetic-acknowledged")))
      #expect(!fixture.model.allowsSendDelay)
      #expect(!model.canEdit && model.canPublish)
      #expect(model.group.confirmed.isEmpty)
    }

    @Test func editingOnePartDoesNotInvalidateSiblingPartOrSteadyAggregates() async throws {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let model = fixture.model
      await model.reload()
      let firstID = model.group.items[0].id
      let secondID = model.group.items[1].id

      func track(_ read: () -> Void) -> (
        stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation
      ) {
        let stream = AsyncStream<Void>.makeStream()
        withObservationTracking(read) { stream.continuation.yield(()) }
        return stream
      }
      func count(
        _ tracked: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)
      ) async -> Int {
        tracked.continuation.finish()
        var total = 0
        for await _ in tracked.stream { total += 1 }
        return total
      }

      // Seed both parts so subsequent ordinary edits do not flip emptyPart/canPublish/hasUnsavedText.
      model.setText("First", for: firstID)
      model.setText("Second", for: secondID)
      #expect(model.hasUnsavedText && model.canPublish && model.emptyPart == nil)

      let siblingReads = track {
        _ = model.text(for: secondID)
        _ = model.remaining(for: secondID)
      }
      let firstReads = track {
        _ = model.text(for: firstID)
        _ = model.remaining(for: firstID)
      }
      let steadyAggregateReads = track {
        _ = model.hasUnsavedText
        _ = model.emptyPart
        _ = model.canPublish
        _ = model.optionsBlockedPart
      }

      model.setText("First edited", for: firstID)
      #expect(await count(siblingReads) == 0)
      #expect(await count(firstReads) == 1)
      #expect(await count(steadyAggregateReads) == 0)
      #expect(model.text(for: firstID) == "First edited")
      #expect(model.remaining(for: firstID) == PostLength.remaining("First edited"))

      // Crossing the 280-character limit flips canPublish without notifying the sibling part.
      let siblingOnLimit = track {
        _ = model.text(for: secondID)
        _ = model.remaining(for: secondID)
      }
      let publishOnLimit = track { _ = model.canPublish }
      model.setText(String(repeating: "a", count: 281), for: firstID)
      #expect(!model.canPublish)
      #expect(await count(siblingOnLimit) == 0)
      #expect(await count(publishOnLimit) == 1)

      // Discarding reverts unsaved text and clears hasUnsavedText.
      let unsavedOnDiscard = track { _ = model.hasUnsavedText }
      let firstOnDiscard = track { _ = model.text(for: firstID) }
      model.discardTextChanges()
      #expect(!model.hasUnsavedText && model.text(for: firstID).isEmpty)
      #expect(await count(unsavedOnDiscard) == 1)
      #expect(await count(firstOnDiscard) == 1)
    }

    @Test func remainingLengthMemoizesPerItemAndAggregatesMatchCoordinatorValidation() async throws
    {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      var counts: [String: Int] = [:]
      let items = (0..<ThreadDraft.maximumItems).map { _ in
        Draft(owner: fixture.owner.id, target: .newPost, text: "")
      }
      let initialGroup = ThreadDraft(owner: fixture.owner.id, items: items)
      let model = ThreadComposerModel(
        owner: fixture.owner, group: initialGroup, threads: fixture.threads,
        drafts: fixture.drafts, attachments: AttachmentStore(root: fixture.root),
        coordinator: fixture.coordinator, publishingAvailable: true,
        measureRemaining: { text in
          counts[text, default: 0] += 1
          return PostLength.remaining(text)
        })
      await model.reload()
      #expect(model.group.items.count == 25)

      func editedGroupSnapshot() -> ThreadDraft {
        var copy = model.group
        for index in copy.items.indices {
          copy.items[index].text = model.text(for: copy.items[index].id)
        }
        return copy
      }

      // Blank 25-part thread: cannot publish, no single emptyPart warning yet.
      #expect(!model.canPublish && model.emptyPart == nil)
      #expect(ThreadPublishCoordinator.unsupportedItem(in: editedGroupSnapshot()) != nil)

      // Fill part 0 only: part 1 is reported as emptyPart.
      model.setText("Part 1", for: model.group.items[0].id)
      #expect(!model.canPublish && model.emptyPart == 1)
      #expect(ThreadPublishCoordinator.unsupportedItem(in: editedGroupSnapshot()) != nil)

      // Fill all 25 parts: thread becomes publishable.
      for index in 1..<model.group.items.count {
        model.setText("Part \(index + 1)", for: model.group.items[index].id)
      }
      #expect(model.canPublish && model.emptyPart == nil)
      #expect(ThreadPublishCoordinator.unsupportedItem(in: editedGroupSnapshot()) == nil)

      // Repeated remaining(for:) reads for the same text do not re-run PostLength.remaining.
      let firstID = model.group.items[0].id
      let uniqueText = "Memoized unique text https://example.invalid/check"
      model.setText(uniqueText, for: firstID)
      let expectedRemaining = PostLength.remaining(uniqueText)
      #expect(model.remaining(for: firstID) == expectedRemaining)
      #expect(model.remaining(for: firstID) == expectedRemaining)
      #expect(model.remaining(for: firstID) == expectedRemaining)
      #expect(counts[uniqueText] == 1)

      // Editing part 0 does not re-measure parts 1..24.
      let totalBeforeKeystroke = counts.values.reduce(0, +)
      let nextUniqueText = "Memoized unique text updated"
      model.setText(nextUniqueText, for: firstID)
      _ = model.remaining(for: firstID)
      _ = model.canPublish
      let totalAfterKeystroke = counts.values.reduce(0, +)
      #expect(totalAfterKeystroke - totalBeforeKeystroke == 1)
      #expect(counts[nextUniqueText] == 1)

      // Over-length part blocks publishing; returning to 280 restores it.
      model.setText(String(repeating: "x", count: 281), for: firstID)
      #expect(!model.canPublish)
      #expect(ThreadPublishCoordinator.unsupportedItem(in: editedGroupSnapshot()) == firstID)
      model.setText(String(repeating: "x", count: 280), for: firstID)
      #expect(model.canPublish)
      #expect(ThreadPublishCoordinator.unsupportedItem(in: editedGroupSnapshot()) == nil)

      // Clearing the last part sets emptyPart to 24 and blocks publishing.
      let lastID = model.group.items[24].id
      model.setText("   ", for: lastID)
      #expect(!model.canPublish && model.emptyPart == 24)
      #expect(ThreadPublishCoordinator.unsupportedItem(in: editedGroupSnapshot()) == lastID)
    }

    @Test func scrollPolicyKeepsEditorVisibleWithoutFightingTallCaretTracking() {
      let viewport = 54.0...482.0  // 428pt visible height above bottom tools

      // Already visible -> no jump.
      #expect(
        ThreadComposerScrollPolicy.anchor(
          editorSpan: ThreadComposerVerticalSpan(minY: 120, maxY: 220),
          rowSpan: ThreadComposerVerticalSpan(minY: 120, maxY: 280),
          visibleRange: viewport
        ) == nil)

      // Bottom-clipped short part -> scroll bottom into view.
      #expect(
        ThreadComposerScrollPolicy.anchor(
          editorSpan: ThreadComposerVerticalSpan(minY: 430, maxY: 530),
          rowSpan: ThreadComposerVerticalSpan(minY: 430, maxY: 590),
          visibleRange: viewport
        ) == .bottom)

      // Top-clipped short part -> scroll top into view.
      #expect(
        ThreadComposerScrollPolicy.anchor(
          editorSpan: ThreadComposerVerticalSpan(minY: -20, maxY: 80),
          rowSpan: ThreadComposerVerticalSpan(minY: -20, maxY: 140),
          visibleRange: viewport
        ) == .top)

      // Row taller than viewport (e.g. attachments or AX5) while editor fits -> anchor top so
      // text field and remaining count stay completely visible.
      #expect(
        ThreadComposerScrollPolicy.anchor(
          editorSpan: ThreadComposerVerticalSpan(minY: 260, maxY: 520),
          rowSpan: ThreadComposerVerticalSpan(minY: 260, maxY: 740),
          visibleRange: viewport
        ) == .top)

      // 12-line tall editor taller than compact viewport and already intersecting -> do not
      // yank away from the caret.
      #expect(
        ThreadComposerScrollPolicy.anchor(
          editorSpan: ThreadComposerVerticalSpan(minY: 40, maxY: 360),
          rowSpan: ThreadComposerVerticalSpan(minY: 40, maxY: 440),
          visibleRange: 54.0...210.0
        ) == nil)

      // Tall editor scrolled completely off below -> bring back on screen.
      #expect(
        ThreadComposerScrollPolicy.anchor(
          editorSpan: ThreadComposerVerticalSpan(minY: 300, maxY: 620),
          rowSpan: ThreadComposerVerticalSpan(minY: 300, maxY: 700),
          visibleRange: 54.0...210.0
        ) == .bottom)

      // Off-screen / unmeasured cell -> center it first.
      #expect(
        ThreadComposerScrollPolicy.anchor(
          editorSpan: nil,
          rowSpan: nil,
          visibleRange: viewport
        ) == .center)
    }

    @Test func resumedPartIDOnlyRestoresEditableUnconfirmedParts() {
      let first = UUID()
      let second = UUID()
      let missing = UUID()
      #expect(
        ThreadComposerScrollPolicy.resumedPartID(
          previousFocusedID: second, itemIDs: [first, second], confirmedCount: 1, canEdit: true
        ) == second)
      #expect(
        ThreadComposerScrollPolicy.resumedPartID(
          previousFocusedID: first, itemIDs: [first, second], confirmedCount: 1, canEdit: true
        ) == nil)
      #expect(
        ThreadComposerScrollPolicy.resumedPartID(
          previousFocusedID: missing, itemIDs: [first, second], confirmedCount: 0, canEdit: true
        ) == nil)
      #expect(
        ThreadComposerScrollPolicy.resumedPartID(
          previousFocusedID: second, itemIDs: [first, second], confirmedCount: 0, canEdit: false
        ) == nil)
    }

    @Test func continuedThreadWithAttachmentOnlyIsNotDiscardedAsEmptyAndPersistsAllMetadata()
      async throws
    {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
      let store = AttachmentStore(root: fixture.root)
      let source = fixture.root.appendingPathComponent("only-photo.png")
      let bytes = Data("attachment-only-photo".utf8)
      try bytes.write(to: source)

      let composer = ComposerModel(
        owner: fixture.owner, drafts: fixture.drafts, attachments: store)
      await composer.addAttachments([
        ComposerPickedAttachment(url: source, contentType: "image/png")
      ])
      let photoID = try #require(composer.attachments.first?.id)
      composer.setAltText("Quiet pier at dawn", for: photoID)
      composer.setWarnings([.adultContent], for: photoID)
      let expectedAttachment = try #require(composer.attachments.first)
      let storedURL = try store.url(for: expectedAttachment, owner: fixture.owner.id)
      #expect(composer.text.isEmpty && composer.canContinueAsThread)

      let handed = try #require(composer.continueAsThread())
      composer.abandonChanges()
      await composer.discard()
      #expect(FileManager.default.fileExists(atPath: storedURL.path))

      let threadModel = ThreadComposerModel(
        owner: fixture.owner, group: handed, threads: fixture.threads, drafts: fixture.drafts,
        attachments: store, coordinator: fixture.coordinator, publishingAvailable: true)
      #expect(
        threadModel.hasUnsavedContinuation && threadModel.needsCloseConfirmation
          && threadModel.discardsWholeThreadOnClose && !threadModel.isEmpty
          && !threadModel.savedIsEmpty)
      await threadModel.reload()
      #expect(
        threadModel.hasUnsavedContinuation && threadModel.needsCloseConfirmation
          && !threadModel.isEmpty && threadModel.emptyPart == 1)
      // Background/onDisappear empty-draft cleanup must never drop an attachment-only thread.
      await threadModel.discardEmptyDraft()
      #expect(!threadModel.deleted && FileManager.default.fileExists(atPath: storedURL.path))
      #expect(
        try await fixture.threads.read(threadModel.group.id, owner: fixture.owner).items[0]
          .attachments == [expectedAttachment])

      // Writing Part 2 and saving via finishEditing confirms the draft and preserves every field.
      threadModel.setText("Second part", for: threadModel.group.items[1].id)
      #expect(await threadModel.finishEditing())
      #expect(!threadModel.hasUnsavedContinuation && !threadModel.needsCloseConfirmation)
      let reopened = try await fixture.threads.read(threadModel.group.id, owner: fixture.owner)
      #expect(reopened.items[0].text.isEmpty)
      #expect(reopened.items[0].attachments == [expectedAttachment])
      #expect(reopened.items[1].text == "Second part")
      #expect(try Data(contentsOf: storedURL) == bytes)
    }

    @Test func discardingOrRemovingPartFromContinuedThreadReclaimsHandedOffFiles() async throws {
      let fixture = try await setup()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
      let store = AttachmentStore(root: fixture.root)

      func makeContinuedThread(name: String) async throws -> (ThreadDraft, URL) {
        let source = fixture.root.appendingPathComponent(name)
        try Data("bytes-\(name)".utf8).write(to: source)
        let composer = ComposerModel(
          owner: fixture.owner, drafts: fixture.drafts, attachments: store)
        composer.text = "Text for \(name)"
        await composer.addAttachments([
          ComposerPickedAttachment(url: source, contentType: "image/png")
        ])
        let first = try #require(composer.attachments.first)
        let file = try store.url(for: first, owner: fixture.owner.id)
        let thread = try #require(composer.continueAsThread())
        composer.abandonChanges()
        return (thread, file)
      }

      // Case 1: discard after initial reload removes both the draft and the attachment file.
      let (discardedAfterReload, file1) = try await makeContinuedThread(name: "discard-1.png")
      let model1 = ThreadComposerModel(
        owner: fixture.owner, group: discardedAfterReload, threads: fixture.threads,
        drafts: fixture.drafts, attachments: store, coordinator: fixture.coordinator,
        publishingAvailable: true)
      await model1.reload()
      #expect(model1.needsCloseConfirmation && model1.discardsWholeThreadOnClose)
      #expect(await model1.discardOnClose() && model1.deleted)
      #expect(!FileManager.default.fileExists(atPath: file1.path))
      #expect(try await fixture.drafts.drafts(owner: fixture.owner).threads.isEmpty)

      // Case 2: discard before reload committed (revision == nil) still cleans up the file.
      let (discardedBeforeReload, file2) = try await makeContinuedThread(name: "discard-2.png")
      let model2 = ThreadComposerModel(
        owner: fixture.owner, group: discardedBeforeReload, threads: fixture.threads,
        drafts: fixture.drafts, attachments: store, coordinator: fixture.coordinator,
        publishingAvailable: true)
      #expect(await model2.discardOnClose() && model2.deleted)
      #expect(!FileManager.default.fileExists(atPath: file2.path))

      // Case 3: removing Part 1 inside the thread editor reclaims its unreferenced file at once.
      let (removedPartThread, file3) = try await makeContinuedThread(name: "remove-part.png")
      let model3 = ThreadComposerModel(
        owner: fixture.owner, group: removedPartThread, threads: fixture.threads,
        drafts: fixture.drafts, attachments: store, coordinator: fixture.coordinator,
        publishingAvailable: true)
      await model3.reload()
      await model3.remove(IndexSet(integer: 0))
      #expect(model3.group.items.count == 1 && !FileManager.default.fileExists(atPath: file3.path))
      #expect(model3.isEmpty && !model3.needsCloseConfirmation)
      #expect(await model3.finishEditing() && model3.deleted)
      #expect(try await fixture.drafts.drafts(owner: fixture.owner).threads.isEmpty)
    }
  }
#endif
