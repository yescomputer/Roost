import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import Testing
import UniformTypeIdentifiers

@testable import RoostUI

private actor DeferredChoicePhoto {
  private var continuation: CheckedContinuation<ComposerPickedAttachment?, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func load() async -> ComposerPickedAttachment? {
    await withCheckedContinuation {
      continuation = $0
      for arrival in arrivals { arrival.resume() }
      arrivals = []
    }
  }
  func entered() async {
    if continuation != nil { return }
    await withCheckedContinuation { arrivals.append($0) }
  }
  func release(_ photo: ComposerPickedAttachment?) {
    continuation?.resume(returning: photo)
    continuation = nil
  }
}

@MainActor struct ComposerChoiceImageTests {
  @MainActor private struct Fixture {
    let root: URL
    let owner: AccountRef
    let drafts: DraftStore
    let files: AttachmentStore
    func editor(_ draft: Draft? = nil) -> ComposerModel {
      ComposerModel(owner: owner, draft: draft, drafts: drafts, attachments: files)
    }
  }

  private func fixture() async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let db = try await PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
    let owner = AccountRef(id: AccountID(userID: "choice-image-editor"), sessionGeneration: 1)
    let context = UUID()
    try await db.beginLogin(account: owner.id, contextID: context)
    try await db.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await db.commitLogin(contextID: context)
    try await db.finishLoginCleanup(contextID: context)
    return Fixture(
      root: root, owner: owner, drafts: DraftStore(persistence: db),
      files: AttachmentStore(root: root))
  }

  private func photo(_ root: URL, _ name: String, type: UTType = .png, frames: Int = 1) throws
    -> URL
  {
    let url = root.appendingPathComponent(name)
    let pixels = try #require(
      unsafe CGContext(
        data: nil, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 128,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    pixels.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    pixels.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
    let output = try #require(
      CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil))
    for _ in 0..<frames {
      CGImageDestinationAddImage(output, try #require(pixels.makeImage()), nil)
    }
    try #require(CGImageDestinationFinalize(output))
    return url
  }

  @Test func imageIntentDraftCopiesReplacementAndExplicitTextConversionPreserveIdentity()
    async throws
  {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let model = f.editor()
    model.addPoll()
    let ids = try #require(model.poll?.choices.map(\.id))
    model.text = "Which afternoon would you choose?"
    model.setPollChoice("A walk", for: ids[0])
    model.setPollChoice("A book", for: ids[1])
    #expect(!model.hasUnsupportedPoll)
    model.usePollImages()
    #expect(model.poll?.isImagePoll == true && model.hasUnsupportedPoll && model.canSave)
    let source = try photo(f.root, "original.png")
    let sourceBytes = try Data(contentsOf: source)
    await model.addPollChoiceImage(from: source, contentType: "image/png", for: ids[0])
    #expect(model.hasUnsupportedPoll)
    await model.addPollChoiceImage(from: source, contentType: "image/png", for: ids[1])
    #expect(!model.hasUnsupportedPoll && model.attachments.isEmpty && !model.canAddAttachment)
    #expect(try Data(contentsOf: source) == sourceBytes)
    #expect(await model.save())
    let saved = try #require(try await f.drafts.drafts(owner: f.owner).drafts.first)
    #expect(saved.allAttachments.count == 2 && saved.attachments.isEmpty)
    let reopened = f.editor(saved)
    #expect(reopened.poll == saved.poll && reopened.draft.id == model.draft.id)
    let old = try #require(reopened.poll?.choices[0].image)
    let oldURL = try #require(reopened.url(for: old))
    let bad = f.root.appendingPathComponent("bad.png")
    try Data("invalid".utf8).write(to: bad)
    await reopened.addPollChoiceImage(from: bad, contentType: "image/png", for: ids[0])
    #expect(reopened.importFailure == .choiceImage && reopened.poll?.choices[0].image == old)
    await reopened.addPollChoiceImage(from: source, contentType: "image/png", for: ids[0])
    let replacement = try #require(reopened.poll?.choices[0].image)
    let replacementURL = try #require(reopened.url(for: replacement))
    #expect(replacement.id != old.id && FileManager.default.fileExists(atPath: oldURL.path))
    reopened.abandonChanges()
    #expect(
      reopened.poll == saved.poll && !FileManager.default.fileExists(atPath: replacementURL.path))
    await reopened.addPollChoiceImage(from: source, contentType: "image/png", for: ids[0])
    #expect(await reopened.save())
    #expect(!FileManager.default.fileExists(atPath: oldURL.path))
    let retained = try #require(reopened.poll)
    reopened.removePollChoiceImage(ids[0])
    reopened.removePollChoiceImage(ids[1])
    #expect(reopened.poll?.isImagePoll == true && reopened.hasUnsupportedPoll)
    #expect(await reopened.save())
    #expect(reopened.draft.allAttachments.isEmpty)
    model.useTextOnlyPoll()
    #expect(model.poll?.isImagePoll == false && !model.hasUnsupportedPoll)
    #expect(
      model.poll?.choices.map(\.id) == ids
        && model.poll?.durationMinutes == retained.durationMinutes)
    #expect(reopened.beginPollChoiceImageSelection(ids[0]))
    #expect(!reopened.canSave && !reopened.canEditPoll)
    reopened.endAttachmentSelection()
    reopened.useTextOnlyPoll()
    #expect(reopened.poll?.imageIntent == nil && !reopened.hasUnsupportedPoll)
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["cancel", "remove-slot", "session"])
  func aLatePickerCannotJoinACancelledRemovedOrSupersededSlot(action: String) async throws {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let model = f.editor()
    model.addPoll()
    model.addPollChoice()
    model.usePollImages()
    let id = try #require(model.poll?.choices.last?.id)
    let original = model.poll
    let pending = DeferredChoicePhoto()
    let load = Task { await model.addPickedPollChoiceImage(for: id) { await pending.load() } }
    await pending.entered()
    #expect(model.importing && !model.canSave && !model.canPost && !model.canEditPoll)
    model.removePollChoice(id)
    model.useTextOnlyPoll()
    model.removePoll()
    #expect(model.poll == original)
    if action == "session" {
      await f.drafts.synchronize(
        AccountRef(id: f.owner.id, sessionGeneration: f.owner.sessionGeneration + 1))
    } else {
      model.cancelAttachmentImport()
      if action == "remove-slot" { model.removePollChoice(id) }
    }
    let late = try photo(f.root, "late.png")
    await pending.release(ComposerPickedAttachment(url: late, contentType: "image/png"))
    await load.value
    #expect(!model.importing && !model.importFailed)
    #expect(model.poll?.choices.allSatisfy { $0.image == nil } == true)
    #expect(!FileManager.default.fileExists(atPath: late.path))
  }

  @Test(arguments: ["gif", "apng", "wrong-mime"])
  func invalidOrAnimatedChoicePhotosDoNotReplaceTheSavedCopy(kind: String) async throws {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let model = f.editor()
    model.addPoll()
    model.usePollImages()
    let id = try #require(model.poll?.choices[0].id)
    let valid = try photo(f.root, "valid.png")
    await model.addPollChoiceImage(from: valid, contentType: "image/png", for: id)
    #expect(await model.save())
    let original = model.poll
    let source = try photo(
      f.root, "rejected.bin", type: kind == "gif" ? .gif : .png, frames: kind == "apng" ? 2 : 1)
    let type = kind == "gif" ? "image/gif" : kind == "wrong-mime" ? "video/mp4" : "image/png"
    await model.addPollChoiceImage(from: source, contentType: type, for: id)
    #expect(model.importFailure == .choiceImage && model.poll == original)
    #expect(FileManager.default.fileExists(atPath: source.path))
  }

  @Test func removedChoiceCopiesAndAccountDraftDeletionAreCleanedWithoutRemovingFilesSources()
    async throws
  {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let model = f.editor()
    model.addPoll()
    model.usePollImages()
    model.addPollChoice()
    let third = try #require(model.poll?.choices.last?.id)
    let source = try photo(f.root, "own-source.png")
    await model.addPollChoiceImage(from: source, contentType: "image/png", for: third)
    let copy = try #require(model.poll?.choices.last?.image)
    let copyURL = try #require(model.url(for: copy))
    model.removePollChoice(third)
    #expect(!FileManager.default.fileExists(atPath: copyURL.path))
    let first = try #require(model.poll?.choices.first?.id)
    await model.addPollChoiceImage(from: source, contentType: "image/png", for: first)
    #expect(await model.save())
    let saved = model.draft
    let savedURL = try #require(saved.allAttachments.first.flatMap { model.url(for: $0) })
    let list = DraftListModel(owner: f.owner, store: f.drafts)
    await list.delete(saved, attachments: f.files)
    #expect(list.drafts.isEmpty && !list.deletionFailed)
    #expect(!FileManager.default.fileExists(atPath: savedURL.path))
    #expect(FileManager.default.fileExists(atPath: source.path))
    let reply = f.editor(
      Draft(owner: f.owner.id, target: .reply(.init(postID: "opaque")), text: ""))
    reply.addPoll()
    #expect(reply.poll == nil && !reply.canAddPoll)
  }
}
