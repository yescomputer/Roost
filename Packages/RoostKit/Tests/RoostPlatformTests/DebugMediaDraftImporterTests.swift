import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

@testable import RoostPlatform
@testable import RoostSynthetic

@MainActor struct DebugMediaDraftImporterTests {
  @Test func commandSelectsOneNonce() {
    let id = UUID()
    let valid = ["--roost-local-media-draft", id.uuidString]
    #expect(DebugMediaDraftImporter.identifier(arguments: valid) == id)
    for wrong in [
      [], ["--roost-local-media-draft"], ["--roost-local-media-draft", "invalid"], valid + valid,
    ] {
      #expect(DebugMediaDraftImporter.identifier(arguments: wrong) == nil)
    }
  }
  @Test(arguments: ["valid", "owner", "path", "hash", "shape", "symlink", "nonce"])
  func localHandoffChecksIdentityAndFilesAndNeverRepeats(mode: String) async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "synthetic-import-owner"), sessionGeneration: 1)
    let login = UUID()
    try await database.beginLogin(account: owner.id, contextID: login)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: login),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: login)
    try await database.finishLoginCleanup(contextID: login)
    let drafts = DraftStore(persistence: database)
    let attachments = AttachmentStore(root: root)
    let id = UUID()
    let folder = root.appendingPathComponent(id.uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let bytes = Data([1, 2, 3])
    let hash = SHA256.hash(data: bytes).lowercaseHex
    try bytes.write(to: folder.appendingPathComponent("photo.png"))
    try bytes.write(to: folder.appendingPathComponent("video.mp4"))
    if mode == "symlink" {
      let outside = root.appendingPathComponent("outside.png")
      try bytes.write(to: outside)
      try FileManager.default.removeItem(at: folder.appendingPathComponent("photo.png"))
      try FileManager.default.createSymbolicLink(
        at: folder.appendingPathComponent("photo.png"), withDestinationURL: outside)
    }
    let request = DebugMediaDraftImporter.Request(
      id: mode == "nonce" ? UUID() : id,
      ownerUserID: mode == "owner" ? "synthetic-other" : owner.id.userID,
      target: .quote(PostIdentity(postID: "synthetic-target")), text: "A scene 🐦",
      files: [
        .init(
          name: mode == "path" ? "../photo.png" : "photo.png", contentType: "image/png",
          sha256: mode == "hash" ? String(repeating: "0", count: 64) : hash),
        .init(
          name: "video.mp4", contentType: mode == "shape" ? "image/gif" : "video/mp4", sha256: hash),
      ])
    let input = folder.appendingPathComponent("request.json")
    try JSONEncoder().encode(request).write(to: input)
    let importer = DebugMediaDraftImporter(root: root)
    if mode != "valid" {
      await #expect(throws: (any Error).self) {
        try await importer.importDraft(
          id: id, owner: owner, drafts: drafts, attachments: attachments)
      }
      #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
      #expect(FileManager.default.fileExists(atPath: input.path))
      return
    }
    let saved = try #require(
      try await importer.importDraft(id: id, owner: owner, drafts: drafts, attachments: attachments)
    )
    #expect(saved.id == id && saved.target == request.target && saved.text == request.text)
    #expect(saved.attachments.count == 2 && saved.attachments.allSatisfy { $0.upload == nil })
    #expect(try await drafts.publication(for: id, owner: owner) == nil)
    #expect(
      try await importer.importDraft(id: id, owner: owner, drafts: drafts, attachments: attachments)
        == nil)
    #expect(try await drafts.drafts(owner: owner).drafts.count == 1)
    #expect(try Data(contentsOf: folder.appendingPathComponent("photo.png")) == bytes)
    try JSONEncoder().encode(request).write(to: input)
    await #expect(throws: (any Error).self) {
      try await importer.importDraft(id: id, owner: owner, drafts: drafts, attachments: attachments)
    }
    #expect(try await drafts.drafts(owner: owner).drafts.count == 1)
  }
}
