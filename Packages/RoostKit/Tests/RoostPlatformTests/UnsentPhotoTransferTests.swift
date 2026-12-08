import CryptoKit
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import RoostUI
import Testing
import UniformTypeIdentifiers

@MainActor @Suite(.serialized) struct UnsentPhotoTransferTests {
  private func photo(_ s: UnsentTestSystem, jpeg: Bool = false) async throws -> Draft {
    try FileManager.default.createDirectory(at: s.root, withIntermediateDirectories: true)
    let source = s.root.appendingPathComponent(jpeg ? "SYNTHETIC.jpg" : "SYNTHETIC.png")
    try SyntheticPhotoFixture.write(to: source, type: jpeg ? .jpeg : .png)
    let attachment = try AttachmentStore(root: s.root).importFile(
      from: source, owner: s.owner.id, contentType: jpeg ? "image/jpeg" : "image/png")
    return try await s.drafts.save(
      Draft(
        owner: s.owner.id, target: .newPost, text: "SYNTHETIC photo", attachments: [attachment]),
      owner: s.owner)
  }
  private func model(_ s: UnsentTestSystem) throws -> UnsentPostsModel {
    UnsentPostsModel(
      owner: s.owner,
      coordinator: UnsentCoordinator(
        service: s.live, drafts: s.drafts, journal: s.journal,
        attachments: AttachmentStore(root: s.root)),
      drafts: s.drafts, journal: s.journal, publisher: try s.publisher(uploads: true))
  }
  @Test(arguments: [false, true], [false, true])
  func plainPNGAndJPEGUploadThenSaveOrScheduleAndConfirm(_ jpeg: Bool, _ scheduled: Bool)
    async throws
  {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let draft = try await photo(s, jpeg: jpeg)
    let file = try AttachmentStore(root: s.root).url(for: draft.attachments[0], owner: s.owner.id)
    let m = try model(s)
    let composer = ComposerModel(
      owner: s.owner, draft: draft, drafts: s.drafts, attachments: AttachmentStore(root: s.root))
    #expect(UnsentEligibility.local(composer.unsentCandidate, scheduled: scheduled) == .supported)
    #expect(
      await composer.moveToX(
        using: m,
        at: scheduled ? Date(timeIntervalSince1970: Double(UnsentTestSystem.seconds)) : nil))
    #expect(m.last?.outcome == .confirmed)
    #expect(await s.transport.uploadSteps == ["INIT", "APPEND", "FINALIZE"])
    #expect(await s.transport.appendedBytes > 0)
    #expect(await s.transport.counts().writes == 1)
    let rows = try await s.live.list(scheduled ? .scheduled : .draft, owner: s.owner)
    #expect(
      rows.count == 1
        && rows[0].content.fields["media_ids"] == .array([.string("SYNTHETIC-photo-media")]))
    #expect(rows.first?.content.text == draft.text)
    #expect(try await s.drafts.drafts(owner: s.owner).drafts.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: file.path()))
  }
  @Test func cancellingAnActualPhotoUploadKeepsColdDraftAndFileWithoutSavingToX() async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let draft = try await photo(s)
    let file = try AttachmentStore(root: s.root).url(for: draft.attachments[0], owner: s.owner.id)
    let before = try SHA256.hash(data: Data(contentsOf: file))
    let latch = UnsentBoundaryLatch()
    await s.transport.setAfterUpload { step in if step == "APPEND" { await latch.enter() } }
    let m = try model(s)
    let work = Task { await m.move(draft) }
    await latch.wait()
    work.cancel()
    await latch.release()
    _ = await work.value
    #expect(await s.transport.uploadSteps == ["INIT", "APPEND"])
    #expect(await s.transport.counts().writes == 0)
    let cold = try await s.coldRestart()
    let reopened = try #require(try await cold.drafts.drafts(owner: cold.owner).drafts.first)
    #expect(reopened.text == draft.text && reopened.attachments == draft.attachments)
    #expect(reopened.options == draft.options && reopened.unsent == nil)
    #expect(try SHA256.hash(data: Data(contentsOf: file)) == before)
    #expect(!m.busy)
  }
  @Test func confirmedPhotoTransferKeepsAnAttachmentSharedByAnotherLocalDraft() async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let draft = try await photo(s)
    let copy = try await s.drafts.save(
      Draft(
        owner: s.owner.id, target: .newPost, text: "SYNTHETIC protected copy",
        attachments: draft.attachments),
      owner: s.owner)
    let file = try AttachmentStore(root: s.root).url(for: copy.attachments[0], owner: s.owner.id)
    let before = try SHA256.hash(data: Data(contentsOf: file))
    let m = try model(s)
    #expect(await m.move(draft)?.outcome == .confirmed)
    let cold = try await s.coldRestart()
    #expect(try await cold.drafts.drafts(owner: cold.owner).drafts == [copy])
    #expect(try SHA256.hash(data: Data(contentsOf: file)) == before)
    #expect(await s.transport.uploadSteps == ["INIT", "APPEND", "FINALIZE"])
    #expect(await s.transport.counts().writes == 1)
  }
}
