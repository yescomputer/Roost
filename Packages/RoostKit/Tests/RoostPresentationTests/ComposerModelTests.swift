import CoreGraphics
import Foundation
import ImageIO
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostSynthetic
@testable import RoostUI

@Suite(.timeLimit(.minutes(1))) @MainActor struct ComposerModelTests {
  @Test func schedulingOwnsThePrimaryActionAndNeverDispatchesAnImmediatePost() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let outcomes = Outcomes([true])
    let publishing = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: outcomes)
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: publishing)
    let opened = Date(timeIntervalSince1970: 1_800_000_000)
    model.text = "A note for tomorrow"
    #expect(model.primaryAction == .post && model.canPost)
    #expect(model.scheduleDate == nil)
    model.setScheduling(true, now: opened)
    let expected = opened.addingTimeInterval(3600)
    #expect(model.primaryAction == .schedule(expected) && model.canSchedule(now: opened))
    #expect(!model.canChangeDestination)
    #expect(!model.canPost)
    #expect(!(await model.post()))
    // Re-rendering or setting an already-on toggle must not move the selected time.
    model.setScheduling(true, now: opened.addingTimeInterval(600))
    #expect(model.scheduleDate == expected)
    for invalid in [opened, opened.addingTimeInterval(-1), opened.addingTimeInterval(600 * 86_400)]
    {
      model.setScheduleDate(invalid)
      #expect(model.primaryAction == .schedule(invalid))
      #expect(!model.canSchedule(now: opened) && !model.canPost)
      #expect(!(await model.post()))
    }
    model.setScheduleDate(expected)
    model.addPoll()
    #expect(model.primaryAction == .schedule(expected))
    #expect(!model.canSchedule(now: opened) && !model.canPost)
    #expect(!(await model.post()))
    model.removePoll()
    model.attachments = [
      DraftAttachment(relativePath: "SYNTHETIC.gif", contentType: "image/gif", byteCount: 1)
    ]
    #expect(!model.canSchedule(now: opened) && !model.canPost)
    #expect(!(await model.post()))
    model.requestPost(after: .off) {}
    #expect(await outcomes.calls == 0)
    model.attachments = []
    model.setScheduling(false)
    #expect(model.primaryAction == .post && model.canPost)
    let reopened = opened.addingTimeInterval(7200)
    model.setScheduling(true, now: reopened)
    #expect(model.scheduleDate == reopened.addingTimeInterval(3600))
  }

  @Test func replyQuoteAndThreadPartEditorsDoNotOfferScheduling() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    for target in [
      DraftTarget.reply(PostIdentity(postID: "parent")), .quote(PostIdentity(postID: "quoted")),
    ] {
      let model = ComposerModel(
        owner: owner, draft: Draft(owner: owner.id, target: target, text: "Reply or quote"),
        drafts: drafts, attachments: attachments)
      #expect(!model.offersScheduling)
      model.setScheduling(true)
      #expect(model.scheduleDate == nil && model.primaryAction == .post)
    }
    let part = Draft(owner: owner.id, target: .newPost, text: "Thread part", threadID: UUID())
    let model = ComposerModel(owner: owner, draft: part, drafts: drafts, attachments: attachments)
    #expect(!model.offersScheduling)
    model.setScheduling(true)
    #expect(model.scheduleDate == nil)
  }

  @Test func anEmptyPollClosesLikeAnEmptyNewDraftButMeaningfulAndSavedEditsNeedConfirmation()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    model.addPoll()
    #expect(model.edited && !model.needsCloseConfirmation && model.canLeaveForDraftSwitch)
    model.text = " \n "
    #expect(!model.needsCloseConfirmation)
    let choice = try #require(model.poll?.choices.first?.id)
    model.setPollChoice("Coffee", for: choice)
    #expect(model.needsCloseConfirmation)
    model.setPollChoice("", for: choice)
    #expect(!model.needsCloseConfirmation)
    model.text = "A question"
    #expect(model.needsCloseConfirmation)
    #expect(await model.save())
    model.text = ""
    #expect(model.needsCloseConfirmation)
  }

  @Test func draftPickerCancelDoesNotSaveAndSwitchPreservesCurrentContext() async throws {
    let (owner, drafts, attachments, root) = try await setup(onDisk: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Saved destination"), owner: owner)
    let current = Draft(
      owner: owner.id, target: .reply(PostIdentity(postID: "synthetic-parent")), text: "")
    let model = ComposerModel(
      owner: owner, draft: current, drafts: drafts, attachments: attachments)
    model.text = "Current reply"
    await model.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "picker.jpg"), contentType: "image/jpeg")
    ])
    let copied = try #require(model.attachments.first)
    let cancelled = model.draftPicker()
    await cancelled.load()
    cancelled.stop()
    #expect(try await drafts.drafts(owner: owner).drafts.map(\.id) == [target.id])
    #expect(model.edited && model.text == "Current reply")
    let picker = model.draftPicker()
    await picker.load()
    #expect(await picker.select(.local(target)))
    #expect(picker.selected == .local(target))
    let reopened = DraftStore(
      persistence: try await PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
    )
    let saved = try #require(
      try await reopened.drafts(owner: owner).drafts.first { $0.id == current.id })
    #expect(saved.text == "Current reply" && saved.target == current.target)
    #expect(saved.attachments == [copied] && saved.revision != nil)
    #expect(!model.edited)
    #expect(model.canLeaveForDraftSwitch)
    // The picker dismisses asynchronously. Its saved selection cannot authorize later edits.
    model.text = "Typed while the picker was closing"
    #expect(!model.canLeaveForDraftSwitch)
    #expect(model.text == "Typed while the picker was closing")
  }

  @Test func draftPickerConflictKeepsTheCurrentEditorAndNewerSavedVersion() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Initial"), owner: owner)
    let destination = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Destination"), owner: owner)
    let model = ComposerModel(owner: owner, draft: saved, drafts: drafts, attachments: attachments)
    model.text = "Unsaved current text"
    var competing = saved
    competing.text = "Newer saved text"
    _ = try await drafts.save(competing, owner: owner)
    let picker = model.draftPicker()
    await picker.load()
    #expect(!(await picker.select(.local(destination))))
    #expect(picker.selected == nil && picker.switchFailed)
    #expect(model.saveState == .conflict && model.edited && model.text == "Unsaved current text")
    #expect(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == saved.id }?.text
        == "Newer saved text")
  }

  @Test func draftPickerWaitsForASaveAndRefusesNewEditsMadeDuringIt() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Destination"), owner: owner)
    let gate = TestSuspension()
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments,
      saveDraft: { draft in
        try await gate.wait()
        return try await drafts.save(draft, owner: owner)
      })
    model.text = "Before save"
    let picker = model.draftPicker()
    await picker.load()
    let selection = Task { await picker.select(.local(target)) }
    try await waitForObservation { model.saveState == .saving }
    model.text = "Edited during save"
    gate.release()
    #expect(!(await selection.value))
    #expect(picker.selected == nil && model.edited && model.text == "Edited during save")
    #expect(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == model.draft.id }?.text
        == "Before save")
  }

  @Test func draftPickerRemoteFailureDoesNotHideLocalDraftsOrSaveAnEmptyEditor() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Destination"), owner: owner)
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    let picker = model.draftPicker(readRemote: { throw URLError(.notConnectedToInternet) })
    await picker.load()
    #expect(picker.remoteFailed && picker.local == [target])
    #expect(await picker.select(.local(target)))
    #expect(try await drafts.drafts(owner: owner).drafts.count == 1)
    let same = ComposerModel(owner: owner, draft: target, drafts: drafts, attachments: attachments)
    same.text = "Still unsaved"
    let samePicker = same.draftPicker()
    await samePicker.load()
    #expect(await samePicker.select(.local(target)))
    #expect(samePicker.selected == nil && same.edited)
    #expect(try await drafts.drafts(owner: owner).drafts.first?.text == "Destination")
  }

  @Test func draftPickerRemoteSelectionSavesLocallyAndRejectsLateAccountResults() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let post = UnsentPost(id: "synthetic-remote", kind: .draft, content: .text("X draft"))
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    model.text = "Local text"
    let picker = model.draftPicker(readRemote: { [post] })
    await picker.load()
    #expect(await picker.select(.remote(post)))
    #expect(picker.selected == .remote(post))
    #expect(try await drafts.drafts(owner: owner).drafts.first?.text == "Local text")
    let gate = TestSuspension()
    let late = model.draftPicker(readRemote: {
      try await gate.wait()
      return [post]
    })
    let loading = Task { await late.load() }
    try await waitForObservation { late.remoteLoading }
    await drafts.synchronize(
      AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1))
    gate.release()
    await loading.value
    #expect(late.remote.isEmpty && late.remoteFailed)
    #expect(!(await late.select(.remote(post))))
    #expect(late.selected == nil && model.text == "Local text")
  }

  @Test func draftSwitchingIsDisabledWhilePickingAttachmentsOrWaitingToSend() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    #expect(model.canSwitchDrafts)
    #expect(model.beginAttachmentSelection())
    #expect(!model.canSwitchDrafts)
    model.endAttachmentSelection()
    let gate = TestSuspension()
    model.sendDelay = SendDelayController(owner: owner, sleep: { _ in try await gate.wait() })
    model.sendDelay.setActive(true)
    model.sendDelay.start(owner: owner, delay: .five, prepare: { true }, valid: { true }, send: {})
    try await waitForObservation { model.sendDelay.isWaiting }
    #expect(!model.canSwitchDrafts)
    model.sendDelay.cancel()
    #expect(model.canSwitchDrafts)
  }

  @Test func delayedPostKeepsADurableDraftAndNeedsExplicitSendAfterReopening() async throws {
    let (owner, drafts, attachments, root) = try await setup(onDisk: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let outcomes = Outcomes([true])
    func coordinator(_ drafts: DraftStore) throws -> PublishCoordinator {
      try offlinePublishCoordinator(
        drafts: drafts, attachments: attachments, scratch: root, publisher: outcomes)
    }
    let clock = TestSuspension()
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: try coordinator(drafts))
    model.sendDelay = SendDelayController(owner: owner, sleep: { _ in try await clock.wait() })
    model.sendDelay.setActive(true)
    model.text = "Saved before the countdown 🐦"
    model.requestPost(after: .five) {}
    try await waitForObservation { model.sendDelay.isWaiting }
    #expect(await outcomes.calls == 0)
    let reopenedStore = DraftStore(
      persistence: try await PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
    )
    let saved = try #require(try await reopenedStore.drafts(owner: owner).drafts.first)
    #expect(saved.text == model.text)
    #expect(try await reopenedStore.publication(for: saved.id, owner: owner) == nil)
    model.sendDelay.setActive(false)
    model.sendDelay.cancel()
    let reopened = ComposerModel(
      owner: owner, draft: saved, drafts: reopenedStore, attachments: attachments,
      publishing: try coordinator(reopenedStore))
    await reopened.refreshPublication()
    #expect(reopened.sendDelay.phase == .idle && reopened.text == saved.text)
    #expect(await outcomes.calls == 0)
    let nextClock = TestSuspension()
    reopened.sendDelay = SendDelayController(
      owner: owner, sleep: { _ in try await nextClock.wait() })
    reopened.sendDelay.setActive(true)
    var completed = false
    reopened.requestPost(after: .five) { completed = true }
    try await waitForObservation { reopened.sendDelay.isWaiting }
    reopened.sendDelay.sendNow()
    reopened.sendDelay.sendNow()
    try await waitForObservation { reopened.sendDelay.phase == .idle }
    #expect(completed)
    #expect(await outcomes.calls == 1)
    #expect(try await reopenedStore.drafts(owner: owner).drafts.isEmpty)
  }

  @Test func communityMixedDestinationPreservesMediaDescriptionsAndSaveReopenIntent()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = SyntheticPostPublisher(
      writes: SyntheticWrites(), threads: try SyntheticThreadPosts(root: root))
    let uploader = MediaUploader(
      commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(), scratch: root)
    func coordinator(community: Int) -> PublishCoordinator {
      PublishCoordinator(
        drafts: drafts, attachments: attachments, uploader: uploader,
        publisher: source,
        category: { _, _ in nil },
        mediaPolicy: PostMediaPolicy(
          newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4, communityMaximum: community))
    }
    let media = (0..<3).map { index in
      DraftAttachment(
        relativePath: "local-\(index)", contentType: index == 1 ? "video/mp4" : "image/png",
        byteCount: 1, altText: index == 1 ? nil : "Photo \(index) 🐦")
    }
    let input = Draft(
      owner: owner.id, target: .newPost, text: "Colour and motion 🐦", attachments: media)
    let closed = ComposerModel(
      owner: owner, draft: input, drafts: drafts, attachments: attachments,
      publishing: coordinator(community: 0), communitySource: source)
    let target = DraftTarget.community(
      CommunityDraftTarget(id: "600001", name: "Local group", broadcast: true))
    #expect(!(await closed.selectDestination(target)))
    #expect(closed.target == .newPost && closed.attachments == media)
    let model = ComposerModel(
      owner: owner, draft: input, drafts: drafts, attachments: attachments,
      publishing: coordinator(community: 4), communitySource: source)
    #expect(await model.selectDestination(target))
    #expect(model.attachments == media && model.text == input.text)
    #expect(model.communityCanPost && model.canPost && model.canAddAttachment && !model.canAddPoll)
    model.text = ""
    #expect(!model.canPost && model.canSave && model.attachments == media)
    model.text = input.text
    #expect(await model.save())
    let stored = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(stored.target == target && stored.attachments == media)
    let reopened = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments,
      publishing: coordinator(community: 4), communitySource: source)
    await reopened.refreshPublication()
    await reopened.refreshCommunity()
    #expect(reopened.canPost && reopened.text == input.text && reopened.attachments == media)
    #expect(await reopened.selectDestination(.newPost))
    #expect(reopened.attachments == media && reopened.text == input.text)
    reopened.text = ""
    #expect(reopened.canPost && reopened.attachments == media)
    reopened.abandonChanges()
    #expect(reopened.target == target && reopened.attachments == media && !reopened.edited)
    let disabled = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments,
      publishing: coordinator(community: 0), communitySource: source)
    await disabled.refreshPublication()
    await disabled.refreshCommunity()
    #expect(!disabled.canPost && disabled.canSave && !disabled.canAddAttachment)
    #expect(disabled.target == target && disabled.attachments == media)
  }

  @Test func draftActivityRestoresOneUncertainIntentWithoutPostingOrDeletingIt() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Keep this uncertain intent"), owner: owner)
    let receipt = try await drafts.beginPublication(saved, owner: owner)
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: Outcomes([]))
    let list = DraftListModel(owner: owner, store: drafts, publishing: coordinator)
    let observer = Task { await list.observePublications() }
    defer { observer.cancel() }
    await list.load()
    try await waitForObservation { !list.publications.isEmpty }
    let activity = try #require(list.activities.first)
    #expect(list.activities.count == 1 && activity.draft == saved)
    #expect(activity.publication?.phase == .failed(.publishing))
    #expect(activity.canOpen && !activity.canDelete)
    await list.delete(saved, attachments: attachments)
    #expect(list.deletionFailed)
    #expect(try await drafts.publication(for: saved.id, owner: owner) == receipt)
    #expect(try await drafts.drafts(owner: owner).drafts == [saved])
    list.stop()
    _ = try await coordinator.restore(saved, owner: owner)
    await observer.value
    #expect(list.activities.isEmpty && list.publications.isEmpty)
  }

  private func editablePhoto(_ root: URL) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("editable.png")
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 256,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    let image = try #require(context.makeImage())
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    return file
  }
  @Test func mediaEditingCancelsWithoutChangesKeepsIdentityAndALTThroughSaveReopenAndUndo()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try editablePhoto(root)
    let original = try Data(contentsOf: file)
    var photo = try attachments.importFile(from: file, owner: owner.id, contentType: "image/png")
    photo.altText = "A red wall."
    photo.upload = UploadedMedia(
      mediaID: "old-original-media", byteCount: original.count,
      sha256: String(repeating: "a", count: 64), uploadedAt: Date(),
      altText: .confirmed("A red wall."))
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "A quiet afternoon", attachments: [photo]),
      owner: owner)
    let model = ComposerModel(owner: owner, draft: saved, drafts: drafts, attachments: attachments)
    let first = try #require(model.beginMediaEdit(photo.id))
    let source = try #require(await model.inspectMediaEdit(first))
    guard case .photo(let info) = source else {
      Issue.record("Expected photo source")
      return
    }
    #expect(
      model.editingMedia && !model.canSave && !model.canAddAttachment
        && !model.canMoveAttachment(photo.id, by: 1))
    model.text = "Must remain unchanged while the editor owns selection"
    #expect(model.text == saved.text)
    let edit = DraftMediaEdit(
      sourceSHA256: info.sha256,
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0.25, y: 0, width: 0.5, height: 1, sourceWidth: info.width, sourceHeight: info.height,
          sourceOrientation: info.orientation)))
    model.cancelMediaEdit(first.id)
    #expect(!model.edited && model.attachments == [photo])
    #expect(!(await model.applyMediaEdit(edit, request: first)))
    let second = try #require(model.beginMediaEdit(photo.id))
    #expect(await model.applyMediaEdit(edit, request: second))
    #expect(
      model.attachments[0].id == photo.id && model.attachments[0].relativePath == photo.relativePath
    )
    #expect(
      model.attachments[0].altText == photo.altText && model.attachments[0].upload == nil
        && model.attachments[0].edit == edit)
    #expect(await model.save())
    let stored = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments)
    #expect(reopened.attachments[0].edit == edit && !reopened.edited)
    let third = try #require(reopened.beginMediaEdit(photo.id))
    #expect(third.attachment.edit == edit)
    reopened.cancelMediaEdit(third.id)
    await reopened.restoreOriginalAttachment(photo.id)
    #expect(
      reopened.attachments[0].edit == nil && reopened.attachments[0].upload == nil
        && reopened.attachments[0].altText == photo.altText)
    #expect(await reopened.save())
    #expect(
      try Data(contentsOf: file) == original
        && Data(contentsOf: try attachments.url(for: photo, owner: owner.id)) == original)
  }
  @Test func cancelledAndSupersededEditorsCannotCommitAndSaveConflictRetainsSelection() async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let photo = try attachments.importFile(
      from: editablePhoto(root), owner: owner.id, contentType: "image/png")
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Original draft", attachments: [photo]),
      owner: owner)
    let model = ComposerModel(owner: owner, draft: saved, drafts: drafts, attachments: attachments)
    let request = try #require(model.beginMediaEdit(photo.id))
    guard case .photo(let info) = await model.inspectMediaEdit(request) else {
      Issue.record("Expected photo")
      return
    }
    let edit = DraftMediaEdit(
      sourceSHA256: info.sha256,
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0, y: 0, width: 0.5, height: 1, sourceWidth: 64, sourceHeight: 32, sourceOrientation: 1
        )))
    let cancelled = Task { await model.applyMediaEdit(edit, request: request) }
    model.cancelMediaEdit(request.id)
    #expect(!(await cancelled.value) && model.attachments == [photo])
    let current = try #require(model.beginMediaEdit(photo.id))
    #expect(await model.applyMediaEdit(edit, request: current))
    var other = saved
    other.text = "Changed in another editor"
    _ = try await drafts.save(other, owner: owner)
    #expect(
      !(await model.save()) && model.saveState == .conflict && model.attachments[0].edit == edit)
    let late = try #require(model.beginMediaEdit(photo.id))
    await drafts.synchronize(
      AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1))
    #expect(!(await model.applyMediaEdit(edit, request: late)))
    #expect(model.attachments[0].edit == edit)
    model.cancelMediaEdit(late.id)
  }
  private func preparedMixedDraft(
    owner: AccountRef, drafts: DraftStore, attachments: AttachmentStore, root: URL
  ) async throws -> Draft {
    var photo = try attachments.importFile(
      from: picked(root, "mixed-photo.png"), owner: owner.id, contentType: "image/png")
    photo.altText = "A blue scene."
    photo.upload = UploadedMedia(
      mediaID: "synthetic-media-photo", byteCount: 64, sha256: String(repeating: "a", count: 64),
      uploadedAt: Date(), altText: .confirmed("A blue scene."), category: "tweet_image")
    var video = try attachments.importFile(
      from: picked(root, "mixed-video.mp4"), owner: owner.id, contentType: "video/mp4")
    video.upload = UploadedMedia(
      mediaID: "synthetic-media-video", byteCount: 64, sha256: String(repeating: "b", count: 64),
      uploadedAt: Date(), category: "amplify_video")
    return try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "A view", attachments: [video, photo]),
      owner: owner)
  }
  @Test func mediaReorderingKeepsIdentityDescriptionsReceiptsAndSourceAcrossReopen() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stored = try await preparedMixedDraft(
      owner: owner, drafts: drafts, attachments: attachments, root: root)
    let model = ComposerModel(owner: owner, draft: stored, drafts: drafts, attachments: attachments)
    #expect(!model.canMoveAttachment(stored.attachments[0].id, by: -1))
    #expect(!model.canMoveAttachment(stored.attachments[1].id, by: 1))
    model.moveAttachment(stored.attachments[1].id, by: -1)
    #expect(model.attachments == Array(stored.attachments.reversed()))
    #expect(model.hasMixedAnimatedAttachments && !model.canPost && model.edited)
    #expect(await model.save())
    let reopened = ComposerModel(
      owner: owner, draft: model.draft, drafts: drafts, attachments: attachments)
    #expect(reopened.attachments == Array(stored.attachments.reversed()))
    #expect(reopened.attachments[0].altText == "A blue scene.")
    #expect(reopened.attachments[0].upload == stored.attachments[1].upload)
    for source in ["mixed-photo.png", "mixed-video.mp4"] {
      #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(source).path))
    }
  }
  @Test(arguments: [1, 2])
  func expandedMixedDraftKeepsEveryPhotoALTAndDisplayedOrderAfterReopen(additionalPhotos: Int)
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    var stored = try await preparedMixedDraft(
      owner: owner, drafts: drafts, attachments: attachments, root: root)
    for index in 0..<additionalPhotos {
      var photo = try attachments.importFile(
        from: picked(root, "extra-\(index).png"), owner: owner.id, contentType: "image/png")
      photo.altText = "Another scene \(index)."
      stored.attachments.append(photo)
    }
    stored = try await drafts.save(stored, owner: owner)
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: Outcomes([]),
      mediaPolicy: .photosVideo)
    let model = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments, publishing: coordinator
    )
    await model.refreshPublication()
    #expect(!model.hasMixedAnimatedAttachments && model.canPost)
    let last = try #require(stored.attachments.last)
    model.moveAttachment(last.id, by: -1)
    #expect(await model.save())
    let saved = try #require(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == stored.id })
    let reopened = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments, publishing: coordinator)
    await reopened.refreshPublication()
    #expect(
      reopened.attachments == model.attachments && !reopened.hasMixedAnimatedAttachments
        && reopened.canPost)
    #expect(reopened.attachments.map(\.altText) == model.attachments.map(\.altText))
    let closed = ComposerModel(owner: owner, draft: saved, drafts: drafts, attachments: attachments)
    #expect(closed.hasMixedAnimatedAttachments && !closed.canPost && closed.canSave)
    #expect(closed.attachments == saved.attachments)
  }

  @Test(arguments: [false, true])
  func targetedMixedDraftKeepsItsDestinationAndKnownACKAcrossEditorReopen(quote: Bool) async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    var stored = try await preparedMixedDraft(
      owner: owner, drafts: drafts, attachments: attachments, root: root)
    let parent = PostIdentity(postID: "synthetic-parent")
    stored.target = quote ? .quote(parent) : .reply(parent)
    stored = try await drafts.save(stored, owner: owner)
    let closed = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: Outcomes([]),
      mediaPolicy: .photosVideo)
    let unavailable = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments, publishing: closed)
    await unavailable.refreshPublication()
    #expect(unavailable.hasMixedAnimatedAttachments && !unavailable.canPost && unavailable.canSave)
    let open = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: Outcomes([]),
      mediaPolicy: PostMediaPolicy(
        newPostMaximum: 4, replyMaximum: quote ? 0 : 4, quoteMaximum: quote ? 4 : 0))
    let model = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments, publishing: open)
    await model.refreshPublication()
    #expect(!model.hasMixedAnimatedAttachments && model.canPost)
    model.moveAttachment(stored.attachments[1].id, by: -1)
    #expect(await model.save())
    let receipt = try await drafts.beginPublication(
      model.draft, owner: owner, requiresMediaVerification: true)
    let post = PostIdentity(postID: "synthetic-created")
    try await drafts.confirmPublication(receipt, post: post, owner: owner)
    let reopened = ComposerModel(
      owner: owner, draft: model.draft, drafts: drafts, attachments: attachments, publishing: open)
    await reopened.refreshPublication()
    #expect(reopened.target == stored.target && reopened.attachments == model.attachments)
    #expect(reopened.postState == .needsVerification(post) && reopened.mediaIntentLocked)
    #expect(!reopened.canPost && !reopened.canSave && reopened.canConfirmPostedPost)
  }

  @Test func restoredMixedAcknowledgementLocksEditingAndOffersOnlyExplicitReadConfirmation()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stored = try await preparedMixedDraft(
      owner: owner, drafts: drafts, attachments: attachments, root: root)
    let receipt = try await drafts.beginPublication(
      stored, owner: owner, requiresMediaVerification: true)
    let post = PostIdentity(postID: "synthetic-mixed-confirmed")
    try await drafts.confirmPublication(receipt, post: post, owner: owner)
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: Outcomes([true]),
      mediaPolicy: .photoVideo)
    let model = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments, publishing: coordinator
    )
    await model.refreshPublication()
    #expect(model.postState == .needsVerification(post))
    #expect(
      model.mediaIntentLocked && model.canConfirmPostedPost && !model.canPost && !model.canSave
        && !model.canAddAttachment)
    model.text = "Must not replace intent"
    model.setAltText("Must not replace ALT", for: stored.attachments[1].id)
    model.moveAttachment(stored.attachments[1].id, by: -1)
    model.removeAttachment(stored.attachments[0].id)
    #expect(model.text == stored.text && model.attachments == stored.attachments && !model.edited)
    #expect(await !model.post())
    #expect(
      try await drafts.publication(for: stored.id, owner: owner)?.mediaVerification == .pending)
  }

  @Test func postDraftDeletionChecksOwnerAndKeepsAChangedDraftAndItsAttachment() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let copy = try attachments.importFile(
      from: try picked(root, "kept.png"), owner: owner.id, contentType: "image/png")
    let savedAttachment = try attachments.url(for: copy, owner: owner.id)
    let first = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "First", attachments: [copy]),
      owner: owner)
    let list = DraftListModel(owner: owner, store: drafts)
    let foreign = Draft(
      id: first.id, owner: AccountID(userID: "100002"), target: first.target, text: first.text,
      attachments: first.attachments, revision: first.revision)
    await list.delete(foreign, attachments: attachments)
    #expect(list.deletionFailed)
    #expect(try await drafts.drafts(owner: owner).drafts.count == 1)
    var changed = first
    changed.text = "Changed in another window"
    let newer = try await drafts.save(changed, owner: owner)
    await list.delete(first, attachments: attachments)
    #expect(list.deletionFailed && !list.failed)
    #expect(list.drafts.first?.text == newer.text)
    #expect(FileManager.default.fileExists(atPath: savedAttachment.path))
    await list.delete(newer, attachments: attachments)
    #expect(!list.deletionFailed && list.drafts.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: savedAttachment.path))
  }

  @Test func pollDurationSavesReopensAndRestoresWithoutChangingChoices() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    model.setPollDuration(totalMinutes: 60)
    #expect(model.poll == nil && !model.edited)
    model.addPoll()
    #expect(model.pollDuration?.totalMinutes == 1440)
    let choices = try #require(model.poll?.choices)
    model.setPollDuration(.hours, to: 2)
    model.setPollDuration(.days, to: 0)
    model.setPollDuration(.minutes, to: 17)
    #expect(model.pollDuration?.totalMinutes == 137 && model.poll?.choices == choices)
    #expect(await model.save())
    let stored = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments)
    #expect(reopened.poll?.durationMinutes == 137 && !reopened.edited)
    reopened.setPollDuration(totalMinutes: 137)
    reopened.setPollDuration(totalMinutes: 4)
    reopened.setPollDuration(.minutes, to: 60)
    #expect(!reopened.edited && reopened.poll?.durationMinutes == 137)
    reopened.setPollDuration(.days, to: 7)
    #expect(reopened.poll?.durationMinutes == 10080 && reopened.edited)
    reopened.abandonChanges()
    #expect(reopened.poll?.durationMinutes == 137 && reopened.poll?.choices == choices)
    #expect(!reopened.edited)
    reopened.setPollDuration(totalMinutes: 5)
    #expect(await reopened.save())
    #expect(try await drafts.drafts(owner: owner).drafts.first?.poll?.durationMinutes == 5)
  }

  @Test func unsupportedSavedDurationRequiresAnExplicitRepair() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stored = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "Question?",
        poll: DraftPoll(
          choices: [.init(label: "One"), .init(label: "Two")], durationMinutes: 10081)),
      owner: owner)
    let model = ComposerModel(owner: owner, draft: stored, drafts: drafts, attachments: attachments)
    #expect(model.pollDuration == nil && model.hasUnsupportedPoll && !model.canPost)
    model.setPollDuration(.days, to: 1)
    #expect(model.poll?.durationMinutes == 10081 && !model.edited)
    model.setPollDuration(totalMinutes: PollDuration.defaultMinutes)
    #expect(model.poll?.durationMinutes == 1440 && model.edited && !model.hasUnsupportedPoll)
    model.abandonChanges()
    #expect(model.poll?.durationMinutes == 10081 && !model.edited)
  }

  @Test(arguments: [3, 4])
  func addedChoicesSaveRemoveAndRestoreWithoutReassigningIdentity(count: Int) async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    #expect(!model.canAddPollChoice && !model.canRemovePollChoice)
    model.addPollChoice()
    #expect(model.poll == nil)
    model.addPoll()
    let original = try #require(model.poll?.choices)
    model.setPollChoice("First", for: original[0].id)
    model.setPollChoice("Second", for: original[1].id)
    for _ in 2..<count { model.addPollChoice() }
    let choices = try #require(model.poll?.choices)
    #expect(choices.count == count && choices.prefix(2).map(\.id) == original.map(\.id))
    #expect(choices.last?.label == "" && !model.canPost && model.canSave)
    #expect(model.canAddPollChoice == (count < 4))
    if count == 4 {
      model.addPollChoice()
      #expect(model.poll?.choices == choices)
    }
    #expect(await model.save())
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments)
    #expect(reopened.poll?.choices == choices && !reopened.edited)
    reopened.removePollChoice(UUID())
    #expect(!reopened.edited)
    for index in 2..<count {
      reopened.setPollChoice("Option \(index + 1)", for: choices[index].id)
    }
    #expect(await reopened.save())
    let lastSaved = reopened.poll
    reopened.removePollChoice(choices[1].id)
    #expect(
      reopened.poll?.choices.map(\.id)
        == choices.enumerated().filter { $0.offset != 1 }.map { $0.element.id })
    #expect(reopened.poll?.choices.last?.label == "Option \(count)")
    if count == 4 { reopened.removePollChoice(choices[0].id) }
    let two = reopened.poll
    reopened.removePollChoice(try #require(two?.choices.first?.id))
    #expect(reopened.poll == two && !reopened.canRemovePollChoice)
    reopened.addPollChoice()
    let replacement = try #require(reopened.poll?.choices.last)
    #expect(!choices.contains { $0.id == replacement.id } && replacement.label.isEmpty)
    reopened.setPollChoice("Stale callback", for: choices[1].id)
    #expect(reopened.poll?.choices.last == replacement)
    reopened.abandonChanges()
    #expect(reopened.poll == lastSaved && !reopened.edited)
  }

  @Test func incompletePollSavesReopensAndAbandonRestoresStableOptions() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    #expect(model.canAddPoll && !model.canSave)
    model.addPoll()
    let original = try #require(model.poll)
    #expect(original.choices.count == 2 && original.durationMinutes == 1440)
    #expect(model.canSave && !model.canAddAttachment && !model.canPost && model.edited)
    model.addPoll()
    #expect(model.poll == original)
    #expect(await model.save())
    let restored = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: restored, drafts: drafts, attachments: attachments)
    #expect(reopened.poll == original && !reopened.edited)
    reopened.setPollChoice("A long label 🐦", for: original.choices[0].id)
    reopened.setPollChoice("Another label", for: original.choices[1].id)
    #expect(reopened.poll?.choices.map(\.id) == original.choices.map(\.id))
    #expect(await reopened.save())
    let savedPoll = reopened.poll
    reopened.removePoll()
    #expect(reopened.canAddAttachment && reopened.edited)
    reopened.abandonChanges()
    #expect(reopened.poll == savedPoll && !reopened.edited)
    reopened.removePoll()
    reopened.text = "Now a plain draft"
    #expect(await reopened.save())
    #expect(try await drafts.drafts(owner: owner).drafts.first?.poll == nil)
  }

  @Test(arguments: ["reply", "quote", "photo"])
  func pollCannotBeAddedToOtherTargetsOrMedia(kind: String) async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let target: DraftTarget =
      switch kind {
      case "reply": .reply(PostIdentity(postID: "one"))
      case "quote": .quote(PostIdentity(postID: "one"))
      default: .newPost
      }
    let model = ComposerModel(
      owner: owner, draft: Draft(owner: owner.id, target: target, text: ""),
      drafts: drafts, attachments: attachments)
    if kind == "photo" {
      await model.addAttachments([
        ComposerPickedAttachment(url: try picked(root, "photo.jpg"), contentType: "image/jpeg")
      ])
    }
    #expect(!model.canAddPoll)
    model.addPoll()
    #expect(model.poll == nil)
    if kind == "photo" {
      model.removeAttachment(try #require(model.attachments.first?.id))
      #expect(model.canAddPoll)
    }
  }

  @Test func pollValidationAndMediaExclusionApplyBeforeSavingAndPosting() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: Outcomes([true]),
      pollCards: SyntheticPollCardCreator().cardCapabilities)
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    model.addPoll()
    let ids = try #require(model.poll?.choices.map(\.id))
    model.setPollChoice("Outside", for: ids[0])
    model.setPollChoice("Inside", for: ids[1])
    #expect(!model.canPost)
    model.text = "Where to spend an afternoon?"
    #expect(model.canPost)
    for value in [" ", "Line\nbreak", String(repeating: "x", count: 4097)] {
      model.setPollChoice(value, for: ids[1])
      #expect(!model.canPost && model.canSave)
    }
    model.setPollChoice("Inside", for: ids[1])
    await model.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "ignored.jpg"), contentType: "image/jpeg")
    ])
    #expect(model.attachments.isEmpty)
    #expect(await model.post())
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
  }

  @Test func unconfirmedPollKeepsOptionsAcrossEditorReopenAndExplicitReview() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let outcome = Outcomes([false, true])
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: outcome,
      pollCards: SyntheticPollCardCreator().cardCapabilities)
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    model.text = "Keep this question?"
    model.addPoll()
    let ids = try #require(model.poll?.choices.map(\.id))
    model.setPollChoice("First", for: ids[0])
    model.setPollChoice("Second", for: ids[1])
    #expect(await !model.post())
    #expect(model.postState == .failed(.publishing) && !model.canPost)
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments, publishing: coordinator)
    await reopened.refreshPublication()
    #expect(reopened.poll == model.poll && !reopened.canPost)
    reopened.setPollChoice("Edited second", for: ids[1])
    #expect(await reopened.prepareForPublicationReview())
    #expect(reopened.outcomeIsUnknown && !reopened.canPost)
    #expect(await outcome.calls == 1)
    #expect(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == saved.id }?.poll?.choices[1]
        .label
        == "Edited second")
    await reopened.acknowledgePostReview()
    #expect(reopened.poll?.choices[1].label == "Edited second" && reopened.canPost)
    #expect(await reopened.post())
    #expect(await outcome.calls == 2)
  }

  @Test func publicationReviewKeepsEditsMadeWhileSavingAndDoesNotUnlockOrResend() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let outcome = Outcomes([false])
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: outcome)
    let original = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    original.text = "Unconfirmed original"
    #expect(await !original.post())
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let gate = TestSuspension()
    let model = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments,
      publishing: coordinator,
      saveDraft: { draft in
        try await gate.wait()
        return try await drafts.save(draft, owner: owner)
      })
    await model.refreshPublication()
    model.text = "Edit before review"
    let review = Task { await model.prepareForPublicationReview() }
    try await waitForObservation { model.saveState == .saving }
    model.text = "Edit while saving"
    gate.release()
    #expect(!(await review.value))
    #expect(model.edited && model.text == "Edit while saving")
    #expect(model.outcomeIsUnknown && !model.canPost)
    #expect(await outcome.calls == 1)
    #expect(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == saved.id }?.text
        == "Edit before review")
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func anotherEditorsPollConfirmationKeepsUnsavedOptionsDirty(durationEdit: Bool) async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let publisher = PausedPostPublisher(.polls, postID: "confirmed-after-reopen")
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: publisher,
      pollCards: SyntheticPollCardCreator().cardCapabilities)
    let submitted = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    submitted.text = "Question?"
    submitted.addPoll()
    let ids = try #require(submitted.poll?.choices.map(\.id))
    submitted.setPollChoice("First", for: ids[0])
    submitted.setPollChoice("Second", for: ids[1])
    submitted.addPollChoice()
    let thirdID = try #require(submitted.poll?.choices.last?.id)
    submitted.setPollChoice("Third", for: thirdID)
    #expect(await submitted.save())
    let local = ComposerModel(
      owner: owner, draft: submitted.draft, drafts: drafts, attachments: attachments,
      publishing: coordinator)
    await local.refreshPublication()
    if durationEdit {
      local.setPollDuration(totalMinutes: 61)
    } else {
      local.setPollChoice("Unsaved choice", for: ids[1])
    }
    let posting = Task { await submitted.post() }
    await publisher.entered()
    #expect(!submitted.canAddPollChoice && !submitted.canRemovePollChoice)
    submitted.removePollChoice(thirdID)
    #expect(submitted.poll?.choices.last?.id == thirdID)
    submitted.removePoll()
    submitted.setPollChoice("Ignored during posting", for: ids[0])
    submitted.setPollDuration(.days, to: 7)
    submitted.setPollDuration(totalMinutes: 5)
    #expect(submitted.poll?.choices[0].label == "First")
    #expect(submitted.poll?.durationMinutes == 1440)
    await publisher.release()
    #expect(await posting.value)
    await local.refreshPublication()
    #expect(local.edited && !local.canPost)
    if durationEdit {
      #expect(local.poll?.durationMinutes == 61)
    } else {
      #expect(local.poll?.choices[1].label == "Unsaved choice")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func pickerLoadingBlocksSaveAndPostAndOwnsItsTemporaryCopy() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: Outcomes([true]))
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    model.text = "Keep this text while Photos loads."
    #expect(model.canSave && model.canPost)
    let provider = PausedPickedAttachment()
    let loading = Task { await model.addPickedAttachments(count: 1) { _ in await provider.load() } }
    await provider.entered()
    #expect(model.importing && !model.canSave && !model.canPost && !model.canAddAttachment)
    #expect(await !model.save())
    #expect(await !model.post())
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
    let source = try picked(root, "temporary.jpg")
    await provider.release(ComposerPickedAttachment(url: source, contentType: "image/jpeg"))
    await loading.value
    #expect(!model.importing && !model.importFailed && model.canSave)
    #expect(model.attachments.count == 1 && model.text == "Keep this text while Photos loads.")
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(model.url(for: model.attachments[0]) != nil)
  }

  @Test(arguments: [false, true])
  func missingOrThrowingPickerProvidersKeepTheDraftAndShowFailure(throwsError: Bool) async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    model.text = "Unsaved text stays here."
    await model.addPickedAttachments(count: 1) { _ in
      if throwsError { throw AttachmentError.sourceUnavailable }
      return nil
    }
    #expect(!model.importing && model.importFailed && model.canSave)
    #expect(model.attachments.isEmpty && model.edited)
    #expect(model.text == "Unsaved text stays here.")
    let original = try picked(root, "original.jpg")
    await model.addAttachments([ComposerPickedAttachment(url: original, contentType: "image/jpeg")])
    #expect(!model.importFailed && model.attachments.count == 1)
    #expect(FileManager.default.fileExists(atPath: original.path))
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["close", "abandon", "discard", "task-cancel"])
  func latePickerResultsAfterLeavingAreRemoved(action: String) async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    let provider = PausedPickedAttachment()
    let loading = Task { await model.addPickedAttachments(count: 1) { _ in await provider.load() } }
    await provider.entered()
    switch action {
    case "abandon": model.abandonChanges()
    case "discard": await model.discard()
    case "task-cancel": loading.cancel()
    default: model.cancelAttachmentImport()
    }
    let source = try picked(root, "late.jpg")
    await provider.release(ComposerPickedAttachment(url: source, contentType: "image/jpeg"))
    await loading.value
    #expect(!model.importing && !model.importFailed && model.attachments.isEmpty && !model.edited)
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func anOldPickerCompletionCannotFinishANewerImport() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    let first = PausedPickedAttachment()
    let old = Task { await model.addPickedAttachments(count: 1) { _ in await first.load() } }
    await first.entered()
    model.cancelAttachmentImport()
    let second = PausedPickedAttachment()
    let current = Task { await model.addPickedAttachments(count: 1) { _ in await second.load() } }
    await second.entered()
    let staleSource = try picked(root, "old.jpg")
    await first.release(ComposerPickedAttachment(url: staleSource, contentType: "image/jpeg"))
    await old.value
    #expect(model.importing && !model.importFailed && model.attachments.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: staleSource.path))
    let currentSource = try picked(root, "current.jpg")
    await second.release(ComposerPickedAttachment(url: currentSource, contentType: "image/jpeg"))
    await current.value
    #expect(!model.importing && !model.importFailed && model.attachments.count == 1)
    #expect(!FileManager.default.fileExists(atPath: currentSource.path))
  }

  @Test(.timeLimit(.minutes(1)))
  func pickerResultsCannotJoinADraftAfterItsSessionIsReplaced() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    model.text = "The old editor keeps its text."
    let provider = PausedPickedAttachment()
    let loading = Task { await model.addPickedAttachments(count: 1) { _ in await provider.load() } }
    await provider.entered()
    let replacement = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    await drafts.synchronize(replacement)
    let source = try picked(root, "old-session.jpg")
    await provider.release(ComposerPickedAttachment(url: source, contentType: "image/jpeg"))
    await loading.value
    #expect(!model.importing && !model.importFailed && model.attachments.isEmpty)
    #expect(model.text == "The old editor keeps its text.")
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(try await drafts.drafts(owner: replacement).drafts.isEmpty)
  }

  @Test(arguments: ["image/gif", "video/mp4", "video/quicktime"])
  func mixedAnimationAndPhotoMustBeRemovedBeforePosting(type: String) async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let media = ComposerMedia()
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(commands: media, policy: try ProcessingWaitPolicy(), scratch: root),
      publisher: Outcomes([]), category: { _, _ in "tweet_gif" })
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    await model.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "animation"), contentType: type)
    ])
    #expect(model.canPost)
    await model.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "photo.png"), contentType: "image/png")
    ])
    #expect(model.hasMixedAnimatedAttachments && !model.canPost)
    #expect(await model.save())
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(model.draft, owner: owner)
    }
    #expect(await media.uploads == 0)
    model.removeAttachment(try #require(model.attachments.last?.id))
    #expect(!model.hasMixedAnimatedAttachments && model.canPost)
  }

  @Test func editedDescriptionsSaveAndAPostRetryKeepsUploadProgress() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let outcomes = Outcomes([false, true])
    let media = ComposerMedia()
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: media, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: outcomes, category: { _, _ in "tweet_image" }, metadata: media)
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    await model.addAttachments([
      ComposerPickedAttachment(url: try editablePhoto(root), contentType: "image/png")
    ])
    let id = try #require(model.attachments.first?.id)
    model.setAltText(String(repeating: "a", count: 1001), for: id)
    #expect(!model.canPost && model.canSave)
    #expect(await model.save())
    model.setAltText("A bridge across the lake.", for: id)
    #expect(model.edited && model.canPost)
    #expect(await !model.post())
    #expect(model.attachments[0].upload?.altText == .confirmed("A bridge across the lake."))
    #expect(model.draft.attachments == model.attachments)
    #expect(!model.canPost)
    await model.acknowledgePostReview()
    #expect(await model.post())
    #expect(await media.uploads == 1)
    #expect(await media.descriptions == ["A bridge across the lake."])
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
  }

  @Test func descriptionsFollowPhotoIdentityWhenAnotherPhotoIsRemoved() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    for name in ["first.png", "second.png"] {
      await model.addAttachments([
        ComposerPickedAttachment(url: try picked(root, name), contentType: "image/png")
      ])
    }
    let first = model.attachments[0].id
    let second = model.attachments[1].id
    model.setAltText("First.", for: first)
    model.setAltText("Second. 第二张。", for: second)
    #expect(await model.save())
    model.removeAttachment(first)
    #expect(model.attachments[0].id == second)
    #expect(model.attachments[0].altText == "Second. 第二张。")
    #expect(await model.save())
    let reopened = ComposerModel(
      owner: owner, draft: model.draft, drafts: drafts, attachments: attachments)
    reopened.setAltText("Unsaved", for: second)
    reopened.abandonChanges()
    #expect(reopened.attachments[0].altText == "Second. 第二张。")
    reopened.setAltText("", for: second)
    #expect(reopened.attachments[0].altText == nil && reopened.edited)
  }

  @Test func filesBatchCopiesSourcesIndependentlyAndRestoresDescriptions() async throws {
    let (owner, drafts, store, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let sources = try ["first.PNG", "second.heic"].map { name in
      let url = try picked(root, name)
      return ComposerPickedAttachment(
        url: url, contentType: ComposerFileTypes.contentType(for: url))
    }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: store)
    await model.addAttachments(sources)
    #expect(model.attachments.map(\.contentType) == ["image/png", "image/heic"])
    #expect(!model.importFailed && !model.importing && model.edited)
    let copies = try model.attachments.map { try store.url(for: $0, owner: owner.id) }
    for (source, copy) in zip(sources, copies) {
      #expect(source.url != copy)
      #expect(try Data(contentsOf: source.url) == Data(contentsOf: copy))
      try FileManager.default.removeItem(at: source.url)
      #expect(FileManager.default.fileExists(atPath: copy.path))
    }
    model.setAltText("A photo from Files.", for: model.attachments[0].id)
    #expect(await model.save())
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(owner: owner, draft: saved, drafts: drafts, attachments: store)
    #expect(reopened.attachments == model.attachments)
    #expect(reopened.attachments[0].altText == "A photo from Files.")
    #expect(reopened.attachments.allSatisfy { reopened.url(for: $0) != nil })
  }

  @Test func filesBatchOverCapacityAddsNothingAndAMissingSourceKeepsTheOthers() async throws {
    let (owner, drafts, store, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: store)
    let source = ComposerPickedAttachment(
      url: try picked(root, "source.jpg"), contentType: "image/jpeg")
    await model.addAttachments(Array(repeating: source, count: 5))
    #expect(model.importFailure == .capacity && model.attachments.isEmpty && !model.edited)
    #expect(attachmentFiles(root).isEmpty)
    await model.addAttachments([
      ComposerPickedAttachment(url: source.url, contentType: source.contentType)
    ])
    let existing = model.attachments
    let files = attachmentFiles(root)
    await model.addAttachments(Array(repeating: source, count: 4))
    #expect(model.importFailure == .capacity && model.attachments == existing)
    #expect(attachmentFiles(root) == files)
    await model.addAttachments([
      source,
      ComposerPickedAttachment(
        url: root.appendingPathComponent("missing.jpg"), contentType: "image/jpeg"),
    ])
    // The readable item joins; the missing one is reported.
    #expect(model.importFailure == .unavailable && model.attachments.count == existing.count + 1)
    #expect(Array(model.attachments.prefix(existing.count)) == existing)
    #expect(attachmentFiles(root).count == files.count + 1)
    #expect(FileManager.default.fileExists(atPath: source.url.path))
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func interruptedBatchRollsBackEarlierCopiesWithoutFalseFailure(superseded: Bool) async throws {
    let (owner, drafts, store, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: store)
    let first = ComposerPickedAttachment(
      url: try picked(root, "first.jpg"), contentType: "image/jpeg")
    let provider = PausedPickedAttachment()
    let loading = Task {
      await model.addPickedAttachments(count: 2) { index in
        if index == 0 { return first }
        return await provider.load()
      }
    }
    await provider.entered()
    #expect(
      model.importing && model.attachments.isEmpty && !model.canSave && !model.canAddAttachment)
    // Items import side by side: the first one's copy lands while the second still loads.
    while attachmentFiles(root).count < 1 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(attachmentFiles(root).count == 1)
    if superseded {
      await drafts.synchronize(
        AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1))
    } else {
      model.cancelAttachmentImport()
    }
    let late = ComposerPickedAttachment(
      url: try picked(root, "late.jpg"), contentType: "image/jpeg")
    await provider.release(late)
    await loading.value
    #expect(!model.importing && !model.importFailed && model.attachments.isEmpty && !model.edited)
    #expect(attachmentFiles(root).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: first.url.path))
    #expect(!FileManager.default.fileExists(atPath: late.url.path))
  }

  @Test func nativeSelectionLocksEditingActionsAndCancellationKeepsDraft() async throws {
    let (owner, drafts, store, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: store)
    model.text = "Keep this text."
    #expect(model.beginAttachmentSelection())
    #expect(
      !model.beginAttachmentSelection() && !model.canSave && !model.canAddAttachment
        && !model.canAddPoll)
    #expect(await !model.save())
    model.endAttachmentSelection()
    #expect(model.canSave && !model.importFailed && model.text == "Keep this text.")
    model.addPoll()
    #expect(!model.beginAttachmentSelection())
  }

  @Test(arguments: [
    ("PNG", "image/png"), ("JPEG", "image/jpeg"), ("jpg", "image/jpeg"),
    ("heic", "image/heic"), ("HEIF", "image/heif"), ("gif", "image/gif"),
    ("mp4", "video/mp4"), ("MOV", "video/quicktime"), ("webp", ""), ("pdf", ""),
  ])
  func filesTypesUseExplicitMediaMIME(pair: (String, String)) {
    let url = URL(fileURLWithPath: "/source." + pair.0)
    #expect(ComposerFileTypes.contentType(for: url) == (pair.1.isEmpty ? nil : pair.1))
  }

  @Test func filePickerOffersOnlyMediaTypesWithAnExplicitMIME() throws {
    let allowed = ComposerFileTypes.allowedContentTypes
    #expect(
      Set(allowed) == [.png, .jpeg, .heic, .heif, .gif, .mpeg4Movie, .quickTimeMovie]
        && Set(allowed).count == allowed.count)
    for type in allowed {
      let pathExtension = try #require(type.preferredFilenameExtension)
      let url = URL(fileURLWithPath: "/source." + pathExtension)
      #expect(ComposerFileTypes.contentType(for: url) == type.preferredMIMEType)
    }
  }

  private func attachmentFiles(_ root: URL) -> Set<String> {
    let directory = root.appendingPathComponent("roost-attachments-v1")
    guard
      let files = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey])
    else { return [] }
    return Set(
      files.compactMap { value -> String? in
        guard let url = value as? URL,
          (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return nil }
        return url.path
      })
  }

  @Test func joinedDirectoryWithoutRoleOffersATargetButFreshNonMemberStillCannotPost() async throws
  {
    let candidate = CommunitySummary(id: "600001", name: "A joined directory item")
    let pending = CommunitySummary(
      id: "600003", name: "Pending", role: "NonMember",
      joinPolicy: "RestrictedJoinRequestsRequireModeratorApproval",
      joinActionType: "CommunityJoinActionUnavailable", joinActionReason: "ViewerRequestPending")
    let choices = CommunityDestinationPicker.candidates(from: [candidate, pending, candidate])
    #expect(choices == [candidate] && choices[0].membershipStatus == nil)
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let writes = SyntheticWrites()
    try await SyntheticApprovalCommunityMembership(writes: writes).setMember(
      false, community: candidate.id, owner: owner)
    let source = SyntheticPostPublisher(
      writes: writes, threads: try SyntheticThreadPosts(root: root))
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, communitySource: source)
    model.text = "A saved thought after membership changed."
    #expect(
      await model.selectDestination(
        .community(
          CommunityDraftTarget(id: candidate.id, name: candidate.name, broadcast: true))))
    #expect(model.communityContext?.community.membershipStatus == .nonMember)
    #expect(!model.communityCanPost && !model.canPost && model.canSave)
    #expect(await model.save())
    #expect(model.target.communityDestination?.id == candidate.id && model.text == model.draft.text)
  }
  @Test func communityDestinationPreservesTextRulesAndIdentityAcrossSaveReopenAndReturnToEveryone()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = SyntheticPostPublisher(
      writes: SyntheticWrites(), threads: try SyntheticThreadPosts(root: root))
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, communitySource: source)
    model.text = "A useful observation."
    let destination = DraftTarget.community(
      CommunityDraftTarget(id: "600001", name: "Synthetic Community", broadcast: true))
    #expect(await model.selectDestination(destination))
    #expect(model.text == "A useful observation." && model.target == destination)
    #expect(model.communityContext?.community.rules?.count == 1 && model.communityCanPost)
    #expect(!model.canAddAttachment && !model.canAddPoll)
    #expect(await model.save())
    let stored = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: stored, drafts: drafts, attachments: attachments, communitySource: source
    )
    #expect(reopened.target == destination && !reopened.edited && !reopened.communityCanPost)
    await reopened.refreshCommunity()
    #expect(reopened.communityCanPost && reopened.text == stored.text)
    #expect(await reopened.selectDestination(.newPost))
    #expect(reopened.canAddAttachment && reopened.canAddPoll && reopened.text == stored.text)
    reopened.abandonChanges()
    #expect(reopened.target == destination && !reopened.edited)
  }
  @Test func communityDisplayReentryUsesTheConfirmedReadAndAFailedRereadKeepsIt() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = CountingComposerCommunitySource(
      base: SyntheticPostPublisher(
        writes: SyntheticWrites(), threads: try SyntheticThreadPosts(root: root)))
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, communitySource: source)
    #expect(
      await model.selectDestination(
        .community(
          CommunityDraftTarget(id: "600001", name: "Synthetic Community", broadcast: true))))
    for _ in 0..<3 { await model.refreshCommunityIfNeeded() }
    #expect(await source.reads == 1)
    #expect(model.communityCanPost)
    // A failed re-read keeps the confirmed membership usable instead of blocking Post.
    await source.fail(true)
    await model.refreshCommunity()
    #expect(model.communityContext != nil && !model.communityReadFailed && model.communityCanPost)
    await source.fail(false)
    await model.refreshCommunityIfNeeded()
    #expect(await source.reads == 2)
    #expect(model.communityCanPost && !model.communityReadFailed)
  }
  @Test func communitySelectionNeverDropsExistingMediaOrPollAndStaleOwnerCannotRetarget()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = SyntheticPostPublisher(
      writes: SyntheticWrites(), threads: try SyntheticThreadPosts(root: root))
    let file = try picked(root, "image.png")
    let image = try attachments.importFile(from: file, owner: owner.id, contentType: "image/png")
    let target = DraftTarget.community(
      CommunityDraftTarget(id: "600001", name: "Synthetic Community", broadcast: true))
    let media = ComposerModel(
      owner: owner,
      draft: Draft(owner: owner.id, target: .newPost, text: "Media stays", attachments: [image]),
      drafts: drafts, attachments: attachments, communitySource: source)
    #expect(!(await media.selectDestination(target)))
    #expect(media.target == .newPost && media.attachments == [image] && media.text == "Media stays")
    let poll = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, communitySource: source)
    poll.addPoll()
    let changedPollTarget = await poll.selectDestination(target)
    #expect(poll.poll != nil && !changedPollTarget)
    await drafts.synchronize(AccountRef(id: owner.id, sessionGeneration: 2))
    let stale = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, communitySource: source)
    #expect(!(await stale.selectDestination(target)))
    #expect(stale.target == .newPost)
  }
  @Test func nonMemberAndPendingCommunityDraftsStaySaveableWithoutJoiningOrApplying() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let writes = SyntheticWrites()
    let source = SyntheticPostPublisher(
      writes: writes, threads: try SyntheticThreadPosts(root: root))
    try await SyntheticApprovalCommunityMembership(writes: writes).requestToJoin(
      answer: "", community: "600003", owner: owner)
    for id in ["600002", "600003"] {
      let model = ComposerModel(
        owner: owner,
        draft: Draft(
          owner: owner.id,
          target: .community(
            CommunityDraftTarget(id: id, name: "An unavailable destination", broadcast: true)),
          text: "Keep this thought"), drafts: drafts, attachments: attachments,
        communitySource: source)
      await model.refreshCommunity()
      #expect(!model.communityCanPost && !model.canPost && model.canSave)
      #expect(await model.save())
      #expect(model.target.communityDestination?.id == id && model.text == "Keep this thought")
    }
  }
  @Test func communityConfirmationRefreshesEachExactDestinationAndDropsSupersededOwners() {
    let first = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
    let other = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
    let next = AccountRef(id: first.id, sessionGeneration: 2)
    let updates = CommunityPostUpdates()
    updates.retain([first, other])
    updates.confirm("same-name-first", owner: first)
    updates.confirm("same-name-second", owner: first)
    updates.confirm("same-name-first", owner: other)
    #expect(updates.version(community: "same-name-first", owner: first) == 1)
    #expect(updates.version(community: "same-name-second", owner: first) == 1)
    #expect(updates.version(community: "same-name-first", owner: other) == 1)
    updates.retain([next, other])
    updates.confirm("same-name-first", owner: first)
    #expect(updates.version(community: "same-name-first", owner: first) == 0)
    #expect(updates.version(community: "same-name-first", owner: next) == 0)
    #expect(updates.version(community: "same-name-first", owner: other) == 1)
  }

  @Test func cachedPublicationPlanFollowsEveryInputAndStaysObservable() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    func fresh() -> PublicationPlan {
      PublicationPlan.evaluate(
        draft: model.unsentCandidate, isThreadItem: model.isThreadItem,
        allowsThreadRootOptions: model.allowsThreadRootOptions, mediaPolicy: model.mediaPolicy,
        hasAnimatedUploader: true, hasVideoUploader: true)
    }
    #expect(model.publicationPlan == fresh())
    #expect(model.remaining == 280)

    // A text read is tracked through the cache: the editor's count still updates.
    let changed = AsyncStream<Void>.makeStream()
    withObservationTracking {
      _ = model.remaining
    } onChange: {
      changed.continuation.yield(())
    }
    model.text = "Read https://example.com"
    var changes = changed.stream.makeAsyncIterator()
    #expect(await changes.next() != nil)
    #expect(model.publicationPlan == fresh())
    #expect(model.remaining == fresh().remainingCharacters)
    #expect(model.remaining == 280 - 5 - 23)
    #expect(model.canPost == false)  // No publishing coordinator.

    // Text-independent option flags agree with the plan without reading the text.
    #expect(model.creationOptionsSupported == fresh().creationOptionsSupported)
    #expect(model.replyAudienceSupported == fresh().replyAudienceSupported)
    #expect(model.hasMixedAnimatedAttachments == fresh().hasMixedAnimatedAttachments)
    let optionReads = AsyncStream<Void>.makeStream()
    withObservationTracking {
      _ = model.creationOptionsSupported
      _ = model.replyAudienceSupported
    } onChange: {
      optionReads.continuation.yield(())
    }
    model.text = "Typing does not touch the option flags"
    optionReads.continuation.finish()
    var optionChanges = optionReads.stream.makeAsyncIterator()
    #expect(await optionChanges.next() == nil)

    // Changing a non-text input replaces the cached plan too.
    model.setMadeWithAI(true)
    #expect(model.options.madeWithAI)
    #expect(model.publicationPlan == fresh())
    model.setMadeWithAI(false)
    model.addPoll()
    #expect(model.poll != nil)
    #expect(model.publicationPlan == fresh())
    #expect(!model.creationOptionsSupported && !model.publicationPlan.creationOptionsSupported)
    model.text = String(repeating: "a", count: 281)
    #expect(model.publicationPlan == fresh())
    #expect(model.remaining == -1)
  }

  private func setup(onDisk: Bool = false) async throws -> (
    AccountRef, DraftStore, AttachmentStore, URL
  ) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database =
      try await
      (onDisk
      ? PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
      : PersistenceActor.open(inMemory: true))
    let account = try await installOfflineLogin(userID: "100001", in: database)
    return (account, DraftStore(persistence: database), AttachmentStore(root: root), root)
  }

  private func picked(_ root: URL, _ name: String) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent(name)
    try Data(repeating: 1, count: 64).write(to: url)
    return url
  }

  /// Posting saves the draft, sends it and removes the draft only once X confirmed the post; a
  /// refused post keeps the draft; text over X's limit, attachments or a missing publisher
  /// never post.
  @Test func postingRemovesTheDraftOnlyOnceXConfirms() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let outcomes = Outcomes([true, false])
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: outcomes)
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    #expect(model.publishingAvailable && !model.canPost)
    model.text = String(repeating: "字", count: 141)
    #expect(model.remaining == -2 && !model.canPost)
    model.text = "A post that X confirms."
    #expect(model.canPost)
    #expect(await model.post())
    #expect(model.postState == .posted(PostIdentity(postID: "created")))
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
    let refused = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    refused.text = "A post that X refuses."
    #expect(await !refused.post())
    #expect(refused.postState == .failed(.publishing))
    #expect(try await drafts.drafts(owner: owner).drafts.map(\.text) == ["A post that X refuses."])
    let offline = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    offline.text = "No publisher."
    #expect(!offline.publishingAvailable && !offline.canPost)
    #expect(await !offline.post())
    let media = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    media.text = "With a photo."
    await media.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "photo.png"), contentType: "image/png")
    ])
    #expect(media.canPost)
    // A photo alone is a post; a kind X was not seen accepting keeps the draft.
    media.text = ""
    #expect(media.canPost)
    await media.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "photo.heic"), contentType: "image/heic")
    ])
    #expect(media.canPost && !media.hasUnsupportedAttachments)
    media.text = String(repeating: "字", count: 141)
    #expect(!media.canPost && !media.hasUnsupportedAttachments)
    media.text = ""
    await media.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "clip.mov"), contentType: "video/quicktime")
    ])
    #expect(!media.canPost && media.hasUnsupportedAttachments)
    #expect(await outcomes.calls == 2)
  }

  @Test func draftsSaveWithTheirRevisionAndConflictsKeepTheText() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    #expect(!model.canSave)
    model.text = "  "
    #expect(!model.canSave)
    model.text = "第一版 draft"
    #expect(model.edited)
    #expect(await model.save())
    #expect(model.saveState == .saved && !model.edited)
    let first = try #require(model.draft.revision)
    model.text += " — edited"
    #expect(await model.save())
    #expect(model.draft.revision != first)

    // Another editor saves the same draft first; this editor keeps its text.
    let other = ComposerModel(
      owner: owner, draft: model.draft, drafts: drafts, attachments: attachments)
    other.text = "from another editor"
    #expect(await other.save())
    model.text = "mine"
    #expect(!(await model.save()))
    #expect(model.saveState == .conflict)
    #expect(model.text == "mine")
    let list = DraftListModel(owner: owner, store: drafts)
    await list.load()
    #expect(list.drafts.map(\.text) == ["from another editor"])
  }

  @Test func attachmentsAreCopiedLimitedAndCleanedUpWhenAbandonedOrDiscarded() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    let photo = try picked(root, "photo.jpg")
    await model.addAttachments([ComposerPickedAttachment(url: photo, contentType: "image/jpeg")])
    #expect(model.attachments.count == 1)
    let saved = try #require(model.url(for: model.attachments[0]))
    #expect(saved != photo && FileManager.default.fileExists(atPath: saved.path))
    #expect(await model.save())
    for index in 0..<3 {
      await model.addAttachments([
        ComposerPickedAttachment(url: try picked(root, "extra-\(index).jpg"), contentType: nil)
      ])
    }
    #expect(model.attachments.count == ComposerModel.maximumAttachments)
    #expect(!model.canAddAttachment)
    let unsaved = model.attachments.dropFirst().compactMap { model.url(for: $0) }
    // Leaving without saving deletes only the copies added since the last save.
    model.abandonChanges()
    #expect(model.attachments.count == 1)
    #expect(unsaved.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    #expect(FileManager.default.fileExists(atPath: saved.path))
    // A missing source is reported and nothing is added.
    await model.addAttachments([
      ComposerPickedAttachment(url: root.appendingPathComponent("gone.jpg"), contentType: nil)
    ])
    #expect(model.importFailed && model.attachments.count == 1)
    // Discarding deletes the draft and its files.
    await model.discard()
    #expect(!FileManager.default.fileExists(atPath: saved.path))
    let list = DraftListModel(owner: owner, store: drafts)
    await list.load()
    #expect(list.drafts.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func closingAndReopeningAComposerOnlyReplacesItsObservation() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let publisher = PausedPostPublisher(.polls, postID: "confirmed-after-reopen")
    let coordinator = try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: publisher)
    let original = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    original.text = "Synthetic composer lifetime"
    let posting = Task { await original.post() }
    await publisher.entered()
    posting.cancel()
    #expect(await !posting.value)
    #expect(await publisher.calls == 1)
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments,
      publishing: coordinator)
    #expect(reopened.checkingPublication && !reopened.canPost)
    await reopened.refreshPublication()
    #expect(reopened.postState == .posting)
    #expect(reopened.publication?.phase == .publishing)
    #expect(reopened.publication?.canCancel == false)
    await reopened.cancelPost()
    #expect(await publisher.calls == 1)
    await publisher.release()
    for await values in await coordinator.updates(owner: owner) {
      if let job = values.first(where: { $0.id == saved.id }), !job.phase.isRunning { break }
    }
    await reopened.refreshPublication()
    #expect(reopened.postState == .posted(PostIdentity(postID: "confirmed-after-reopen")))
    #expect(!reopened.canPost)
    #expect(await publisher.calls == 1)
  }

  @Test func reopeningAnUncertainPostCannotResendAfterEditingWithoutAcknowledgement() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let publisher = Outcomes([false, true])
    func coordinator() throws -> PublishCoordinator {
      try offlinePublishCoordinator(
        drafts: drafts, attachments: attachments, scratch: root, publisher: publisher)
    }
    let original = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: try coordinator())
    original.text = "First attempt"
    #expect(await !original.post())
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let reopened = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments,
      publishing: try coordinator())
    await reopened.refreshPublication()
    #expect(reopened.postState == .failed(.publishing) && !reopened.canPost)
    reopened.text = "Edited after an uncertain response"
    #expect(await reopened.save())
    #expect(!reopened.canPost)
    #expect(await !reopened.post())
    #expect(await publisher.calls == 1)
    await reopened.acknowledgePostReview()
    #expect(reopened.canPost)
    #expect(await reopened.post())
    #expect(await publisher.calls == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func anotherEditorsConfirmationKeepsLocalTextAttachmentsAndDescriptionsDirty() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let publisher = PausedPostPublisher(.polls, postID: "confirmed-after-reopen")
    let media = ComposerMedia()
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: media, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: publisher, category: { _, _ in "tweet_image" }, metadata: media)
    let submitted = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    submitted.text = "Submitted text"
    await submitted.addAttachments([
      ComposerPickedAttachment(url: try editablePhoto(root), contentType: "image/png")
    ])
    #expect(await submitted.save())
    let local = ComposerModel(
      owner: owner, draft: submitted.draft, drafts: drafts, attachments: attachments,
      publishing: coordinator)
    await local.refreshPublication()
    local.text = "Unsaved local text"
    local.setAltText("Unsaved description", for: local.attachments[0].id)
    await local.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "local.png"), contentType: "image/png")
    ])
    let localIDs = local.attachments.map(\.id)
    let posting = Task { await submitted.post() }
    await publisher.entered()
    await local.refreshPublication()
    #expect(local.postState == .posting && local.edited)
    await publisher.release()
    #expect(await posting.value)
    await local.refreshPublication()
    #expect(local.postState == .posted(PostIdentity(postID: "confirmed-after-reopen")))
    #expect(local.text == "Unsaved local text")
    #expect(local.attachments.map(\.id) == localIDs)
    #expect(local.attachments[0].altText == "Unsaved description")
    #expect(local.edited)
    #expect(!local.canPost)
  }

  @Test func midSaveEditReturnsFalseAndBlocksAttachmentRemovalDuringSave() async throws {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let entered = AsyncStream<Void>.makeStream()
    var releaseContinuation: CheckedContinuation<Void, Never>?
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments,
      saveDraft: { draft in
        entered.continuation.yield(())
        await withCheckedContinuation { releaseContinuation = $0 }
        return try await drafts.save(draft, owner: owner)
      })
    model.text = "Initial"
    await model.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "unsaved.png"), contentType: "image/png")
    ])
    let attachment = try #require(model.attachments.first)
    let fileURL = try attachments.url(for: attachment, owner: owner.id)
    var enteredIterator = entered.stream.makeAsyncIterator()
    let saving = Task { await model.save() }
    _ = await enteredIterator.next()
    #expect(model.saveState == .saving)
    // Removing a newly added attachment while saving is blocked so the file stays intact.
    model.removeAttachment(attachment.id)
    #expect(model.attachments.map(\.id) == [attachment.id])
    #expect(FileManager.default.fileExists(atPath: fileURL.path))
    // Typing while saving keeps `edited == true` and causes `save()` to return false.
    model.text = "Initial + late edit"
    releaseContinuation?.resume()
    #expect(await saving.value == false)
    #expect(model.edited)
    #expect(model.draft.text == "Initial")
    #expect(FileManager.default.fileExists(atPath: fileURL.path))
  }

  @Test
  func typingDoesNotInvalidateComposerShellModelPropertiesWhileCloseConfirmationTracksCanSave()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    // First edit transitions `edited` from false -> true.
    model.text = "H"
    #expect(model.edited && model.canSave)

    func track(_ read: () -> Void) -> (
      stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation
    ) {
      let stream = AsyncStream<Void>.makeStream()
      withObservationTracking(read) { stream.continuation.yield(()) }
      return stream
    }
    func finish(
      _ tracked: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)
    ) async -> Int {
      tracked.continuation.finish()
      var count = 0
      for await _ in tracked.stream { count += 1 }
      return count
    }

    // Properties read by ComposerView.body after extracting ComposerCloseConfirmation.
    let shellReads = track {
      _ = model.isThreadItem
      _ = model.target
      _ = model.attachments
      _ = model.poll
      _ = model.videoSource
      _ = model.remoteGif
      _ = model.saveState
      _ = model.postState
      _ = model.edited
      _ = model.scheduleDate
      _ = model.publishingAvailable
      _ = model.importing
      _ = model.selectingAttachments
      _ = model.mediaIntentLocked
      _ = model.checkingPublication
      _ = model.canAddAttachment
      _ = model.canAddPoll
      _ = model.hasMixedAnimatedAttachments
      _ = model.hasUnsupportedAttachments
      _ = model.sendDelay.showsFeedback
      _ = model.sendDelay.locksEditing
      _ = model.sendDelay.phase
    }
    // Extracted modifier reads `canSave`, which does observe text changes.
    let closeAlertReads = track { _ = model.canSave }

    model.text = "Hello"
    model.text = "Hello world"
    #expect(await finish(shellReads) == 0)
    #expect(await finish(closeAlertReads) == 1)
  }

  @Test func attachmentURLCacheReusesResolvedURLAndInvalidatesOnRemovalOrReplacement() async throws
  {
    let (owner, drafts, baseStore, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let countingStore = CountingAttachmentStore(base: baseStore)
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: countingStore)
    await model.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "one.png"), contentType: "image/png")
    ])
    let attachment = try #require(model.attachments.first)

    // Three reads resolve the address once.
    let beforeReads = countingStore.urlLookups
    let first = try #require(model.url(for: attachment))
    let second = try #require(model.url(for: attachment))
    let third = try #require(model.url(for: attachment))
    #expect(first == second && second == third)
    #expect(countingStore.urlLookups == beforeReads + 1)

    // Removing the attachment evicts the cache and deletes the unsaved file.
    model.removeAttachment(attachment.id)
    #expect(model.url(for: attachment) == nil)

    // Replacing with a new attachment resolves freshly and caches under the new identity.
    await model.addAttachments([
      ComposerPickedAttachment(url: try picked(root, "two.png"), contentType: "image/png")
    ])
    let replacement = try #require(model.attachments.first)
    let beforeReplacement = countingStore.urlLookups
    let replacementFirst = try #require(model.url(for: replacement))
    let replacementSecond = try #require(model.url(for: replacement))
    #expect(replacementFirst == replacementSecond && replacementFirst != first)
    #expect(countingStore.urlLookups == beforeReplacement + 1)

    // Abandoning changes clears the cache and removes the unsaved replacement file.
    model.abandonChanges()
    #expect(model.url(for: replacement) == nil)
  }

  @Test func addPollChoiceReturnsNewChoiceIDAndFocusPolicyMovesToAdjacentChoiceOnRemoval()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await installOfflineLogin(userID: "poll-focus", in: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(
      owner: owner, draft: Draft(owner: owner.id, target: .newPost, text: ""),
      drafts: DraftStore(persistence: database),
      attachments: AttachmentStore(root: root))

    model.addPoll()
    let third = try #require(model.addPollChoice())
    #expect(model.poll?.choices.last?.id == third)
    let fourth = try #require(model.addPollChoice())
    #expect(model.poll?.choices.last?.id == fourth)
    #expect(model.addPollChoice() == nil)

    let ids = try #require(model.poll?.choices.map(\.id))
    // Removing the focused last choice moves focus to the previous choice.
    #expect(
      ComposerPollFocusPolicy.nextFocusedChoiceAfterRemoval(
        removingID: ids[3], focusedID: ids[3], choiceIDs: ids
      ) == ids[2])
    // Removing a focused middle choice moves focus to the next adjacent choice.
    #expect(
      ComposerPollFocusPolicy.nextFocusedChoiceAfterRemoval(
        removingID: ids[1], focusedID: ids[1], choiceIDs: ids
      ) == ids[2])
    // Removing a focused first choice moves focus to the next adjacent choice.
    #expect(
      ComposerPollFocusPolicy.nextFocusedChoiceAfterRemoval(
        removingID: ids[0], focusedID: ids[0], choiceIDs: ids
      ) == ids[1])
    // Removing an unfocused choice preserves the current focus.
    #expect(
      ComposerPollFocusPolicy.nextFocusedChoiceAfterRemoval(
        removingID: ids[2], focusedID: ids[0], choiceIDs: ids
      ) == ids[0])
    #expect(
      ComposerPollFocusPolicy.nextFocusedChoiceAfterRemoval(
        removingID: ids[2], focusedID: nil, choiceIDs: ids
      ) == nil)
  }

  @Test func threadContinuationPolicyTruthTableCoversSupportedAndUnsupportedShapes() throws {
    let photo = DraftAttachment(relativePath: "a.png", contentType: "image/png", byteCount: 12)
    let photo2 = DraftAttachment(relativePath: "b.jpg", contentType: "image/jpeg", byteCount: 16)
    let localGif = DraftAttachment(relativePath: "c.gif", contentType: "image/gif", byteCount: 24)
    let video = DraftAttachment(relativePath: "d.mp4", contentType: "video/mp4", byteCount: 64)
    let video2 = DraftAttachment(
      relativePath: "e.mov", contentType: "video/quicktime", byteCount: 64)
    let unknown = DraftAttachment(
      relativePath: "f.pdf", contentType: "application/pdf", byteCount: 8)
    var taggedPhoto = photo
    taggedPhoto.taggedUsers = [
      try #require(
        MediaTaggedUser(user: UserIdentity(userID: "42"), name: "Reader", username: "reader"))
    ]
    let gifURL = try #require(
      URL(string: "https://media3.giphy.com/media/v1.synthetic/alpha/giphy.gif"))
    let remoteGif = DraftAttachment(
      remoteGif: try #require(
        DraftRemoteGif(
          provider: .giphy, assetID: "alpha", sourceURL: gifURL, previewURL: gifURL,
          thumbnailURL: nil, originalAltText: "Wave", width: 200, height: 200)),
      altText: "Wave")
    var videoWithAlt = video
    videoWithAlt.altText = "Unexpected"
    var photoWithMeta = photo
    photoWithMeta.altText = "Blue sky"
    photoWithMeta.setWarnings([.adultContent, .other])
    photoWithMeta.edit = DraftMediaEdit(
      sourceSHA256: String(repeating: "a", count: 64),
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0.1, y: 0.1, width: 0.5, height: 0.5, sourceWidth: 100, sourceHeight: 100,
          sourceOrientation: 1)))

    // Baseline empty and whitespace-only drafts cannot continue.
    #expect(!ComposerThreadContinuationPolicy.canContinue(.init()))
    #expect(!ComposerThreadContinuationPolicy.canContinue(.init(text: " \n\t ")))
    // Text-only, photo-only, text+photos with metadata, local GIF, and single video are allowed.
    #expect(ComposerThreadContinuationPolicy.canContinue(.init(text: "Opening")))
    #expect(ComposerThreadContinuationPolicy.canContinue(.init(attachments: [photo])))
    #expect(
      ComposerThreadContinuationPolicy.canContinue(
        .init(text: "Look", attachments: [photoWithMeta, photo2])))
    #expect(ComposerThreadContinuationPolicy.canContinue(.init(attachments: [localGif])))
    #expect(ComposerThreadContinuationPolicy.canContinue(.init(attachments: [video])))
    // Upload availability gates local GIF and video.
    #expect(
      !ComposerThreadContinuationPolicy.canContinue(
        .init(attachments: [localGif], uploads: PostUploadAvailability(gif: false, video: true))))
    #expect(
      !ComposerThreadContinuationPolicy.canContinue(
        .init(attachments: [video], uploads: PostUploadAvailability(gif: true, video: false))))
    // Mixed photo+video depends on threadMediaPolicy and video upload availability.
    let mixedPolicy = PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 0)
    #expect(
      !ComposerThreadContinuationPolicy.canContinue(
        .init(attachments: [photo, video], threadMediaPolicy: .ordinary)))
    #expect(
      ComposerThreadContinuationPolicy.canContinue(
        .init(attachments: [photo, video], threadMediaPolicy: mixedPolicy)))
    #expect(
      !ComposerThreadContinuationPolicy.canContinue(
        .init(
          attachments: [photo, video], threadMediaPolicy: mixedPolicy,
          uploads: PostUploadAvailability(gif: true, video: false))))
    // Shapes refused by ThreadPublishCoordinator never show the entry.
    for unsupported in [
      [remoteGif], [taggedPhoto], [video, video2], [localGif, photo], [unknown], [videoWithAlt],
      [photo, photo, photo, photo, photo],
    ] {
      #expect(
        !ComposerThreadContinuationPolicy.canContinue(
          .init(text: "Text", attachments: unsupported, threadMediaPolicy: mixedPolicy)))
    }
    // Non-newPost targets, saved drafts, polls, options, schedule, videoSource, busy/locked states.
    let blockedInputs: [ComposerThreadContinuationPolicy.Input] = [
      .init(isThreadItem: true, text: "A"),
      .init(target: .reply(PostIdentity(postID: "1")), text: "A"),
      .init(target: .quote(PostIdentity(postID: "1")), text: "A"),
      .init(
        target: .community(CommunityDraftTarget(id: "1", name: "C", broadcast: false)), text: "A"),
      .init(isSavedDraft: true, text: "A"),
      .init(text: "A", hasPoll: true),
      .init(text: "A", hasDefaultOptions: false),
      .init(text: "A", hasScheduleDate: true),
      .init(text: "A", hasVideoSource: true),
      .init(text: "A", isPostIdle: false),
      .init(text: "A", isSaving: true),
      .init(text: "A", isImporting: true),
      .init(text: "A", isSelectingAttachments: true),
      .init(text: "A", isEditingMedia: true),
      .init(text: "A", isMovingToX: true),
      .init(text: "A", isCheckingPublication: true),
      .init(text: "A", isMediaIntentLocked: true),
      .init(text: "A", isSendDelayLocked: true),
      .init(text: "A", hasHandedOff: true),
    ]
    for input in blockedInputs {
      #expect(!ComposerThreadContinuationPolicy.canContinue(input))
    }
  }

  @Test func continueAsThreadTransfersAttachmentsVerbatimAndPreventsReentryOrCleanupDeletion()
    async throws
  {
    let (owner, drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let firstSource = root.appendingPathComponent("first.png")
    let secondSource = root.appendingPathComponent("second.jpg")
    let firstBytes = Data("first-photo-bytes".utf8)
    let secondBytes = Data("second-photo-bytes".utf8)
    try firstBytes.write(to: firstSource)
    try secondBytes.write(to: secondSource)

    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    #expect(!model.canContinueAsThread)
    await model.addAttachments([
      ComposerPickedAttachment(url: firstSource, contentType: "image/png"),
      ComposerPickedAttachment(url: secondSource, contentType: "image/jpeg"),
    ])
    #expect(model.attachments.count == 2 && model.canContinueAsThread)
    model.text = "Part one with photos"
    let firstID = model.attachments[0].id
    let secondID = model.attachments[1].id
    model.setAltText("Harbor sunrise", for: firstID)
    model.setWarnings([.graphicViolence, .other], for: firstID)
    let crop = DraftMediaEdit(
      sourceSHA256: String(repeating: "c", count: 64),
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0.0, y: 0.0, width: 0.8, height: 0.8, sourceWidth: 400, sourceHeight: 300,
          sourceOrientation: 1)))
    model.attachments[1].edit = crop
    let expected = model.attachments
    let firstFile = try attachments.url(for: expected[0], owner: owner.id)
    let secondFile = try attachments.url(for: expected[1], owner: owner.id)

    let thread = try #require(model.continueAsThread())
    #expect(thread.owner == owner.id && thread.revision == nil && thread.items.count == 2)
    #expect(thread.items[0].text == "Part one with photos")
    #expect(thread.items[0].attachments == expected)
    #expect(thread.items[1].text.isEmpty && thread.items[1].attachments.isEmpty)
    // Re-entrancy guard and teardown safety: second call returns nil, and closing/discarding the
    // old composer cannot delete transferred attachment files.
    #expect(!model.canContinueAsThread && !model.needsCloseConfirmation)
    #expect(model.continueAsThread() == nil)
    model.abandonChanges()
    await model.discard()
    #expect(try Data(contentsOf: firstFile) == firstBytes)
    #expect(try Data(contentsOf: secondFile) == secondBytes)
    #expect(try attachments.url(for: thread.items[0].attachments[0], owner: owner.id) == firstFile)
    #expect(try attachments.url(for: thread.items[0].attachments[1], owner: owner.id) == secondFile)
    #expect(secondID == thread.items[0].attachments[1].id)
  }

}

private final class CountingAttachmentStore: ForwardingAttachmentStoring {
  let base: AttachmentStore
  private let lookups = Mutex(0)
  var urlLookups: Int { lookups.withLock { $0 } }

  init(base: AttachmentStore) { self.base = base }

  func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
    lookups.withLock { $0 += 1 }
    return try base.url(for: attachment, owner: owner)
  }
}

/// Ignores cancellation like a slow provider can, to exercise late-result ownership.
private actor PausedPickedAttachment {
  private var waiting: CheckedContinuation<ComposerPickedAttachment?, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func load() async -> ComposerPickedAttachment? {
    await withCheckedContinuation { continuation in
      waiting = continuation
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
    }
  }
  func entered() async {
    if waiting == nil { await withCheckedContinuation { arrivals.append($0) } }
  }
  func release(_ source: ComposerPickedAttachment?) {
    waiting?.resume(returning: source)
    waiting = nil
  }
}

/// Confirms or refuses each post in turn.
private actor Outcomes: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .poll] }
  private var remaining: [Bool]
  private(set) var calls = 0
  init(_ outcomes: [Bool]) { remaining = outcomes }
  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    guard case .poll = validation else { throw PublishingError.unavailable }
  }

  /// The write is reported as dispatched before its outcome is decided.
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .standard, .poll:
      try await beforeSend()
      calls += 1
      onDispatched()
      guard !remaining.isEmpty, remaining.removeFirst() else { throw PublishingError.rejected }
      return PostIdentity(postID: "created")
    default:
      throw PublishingError.unavailable
    }
  }
}

private actor ComposerMedia: MediaUploadCommands, PhotoMetadataWriting {
  private(set) var uploads = 0
  private(set) var descriptions: [String] = []
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) -> String
  {
    uploads += 1
    return "photo"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) {}
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    .succeeded
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState { .succeeded }
  func setAltText(_ text: String, mediaID: String, owner: AccountRef) { descriptions.append(text) }
}

/// Synthetic community reader; publishing is outside this display-read test.
private actor CountingComposerCommunitySource: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.community] }
  let base: SyntheticPostPublisher
  var reads = 0
  private var failing = false
  init(base: SyntheticPostPublisher) { self.base = base }
  func fail(_ value: Bool) { failing = value }
  func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext {
    reads += 1
    if failing { throw URLError(.notConnectedToInternet) }
    return try await base.readCommunity(id, owner: owner)
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity { throw CommunityPostingError.unavailable }
}
