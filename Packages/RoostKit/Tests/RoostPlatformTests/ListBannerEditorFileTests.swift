import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import Synchronization
import Testing

private final class BannerEditorFileFaults: ListBannerFileIO, Sendable {
  enum Fault: Equatable, Sendable { case none, initialSave, fileRemoval, manifestRemoval }
  let fault = Mutex(Fault.none)
  func save(_ data: Data, to file: URL) throws {
    if fault.withLock({ $0 == .initialSave }) { throw CocoaError(.fileWriteNoPermission) }
    try SystemListBannerFileIO().save(data, to: file)
  }
  func remove(_ file: URL) throws {
    if fault.withLock({
      $0 == .fileRemoval && file.pathExtension == "png"
        || $0 == .manifestRemoval && file.pathExtension == "json"
    }) {
      throw CocoaError(.fileWriteNoPermission)
    }
    try FileManager.default.removeItem(at: file)
  }
}
struct ListBannerEditorFileTests {
  let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-banner-files"), sessionGeneration: 1)
  @Test(arguments: [false, true], ["cancel", "interrupted", "file-removal", "manifest-removal"])
  func selectedAndPreparedFilesRemainRecoverableUntilRemovalReallySucceeds(
    _ prepared: Bool, _ exit: String
  ) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent("SYNTHETIC-shared-source.png")
    try SyntheticPhotoFixture.write(to: source, width: 1200, height: 400)
    let original = try Data(contentsOf: source)
    let io = BannerEditorFileFaults()
    let journal = ListBannerFileJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root), io: io)
    let id = try journal.begin(owner: owner)
    let output = try journal.withDirectory(id, owner: owner) { directory in
      let selected = directory.appendingPathComponent(UUID().uuidString + ".png")
      try FileManager.default.copyItem(at: source, to: selected)
      if !prepared { return selected }
      let input = try PhotoUploadPreparation.inspectForEditing(selected, mediaType: "image/png")
      let crop = try ProfilePhotoPreparation.crop(
        input, slot: .banner, horizontal: 0.5, vertical: 0.5, zoom: 1)
      return try ListBannerPreparation.prepare(
        selected, mediaType: "image/png", source: input, crop: crop, directory: directory)
    }
    #expect(try journal.retryPending() == 0 && FileManager.default.fileExists(atPath: output.path))
    if exit == "file-removal" { io.fault.withLock { $0 = .fileRemoval } }
    if exit == "manifest-removal" { io.fault.withLock { $0 = .manifestRemoval } }
    if exit == "cancel" {
      try journal.discard(id, owner: owner)
    } else if exit != "interrupted" {
      #expect(throws: (any Error).self) { try journal.discard(id, owner: owner) }
      #expect(try journal.pendingIDs() == [id])
      #expect(
        try ListBannerFileJournal(
          root: try ApplicationSupportRoot.temporaryForTesting(root), io: io
        )
        .retryPending() == 1)
    }
    io.fault.withLock { $0 = .none }
    let cold = ListBannerFileJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root), io: io)
    #expect(try cold.retryPending() == 0)
    #expect(try cold.pendingIDs().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: source) == original)
  }
  @Test func anInitialLedgerFailurePreventsCreatingAnySelectedCopy() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let io = BannerEditorFileFaults()
    io.fault.withLock { $0 = .initialSave }
    let journal = ListBannerFileJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root), io: io)
    #expect(throws: (any Error).self) { try journal.begin(owner: owner) }
    #expect(try journal.pendingIDs().isEmpty)
    #expect(
      !FileManager.default.fileExists(
        atPath: root.appendingPathComponent("ListBannerPreparation/files").path))
  }
  @Test(arguments: ["symlink", "foreign-owner", "unexpected-file", "future-record"])
  func recoveryDoesNotDeleteSharedOrUnrecognizedFiles(_ fault: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent("SYNTHETIC-protected.png")
    let bytes = Data("SYNTHETIC protected attachment".utf8)
    try bytes.write(to: source)
    let journal = ListBannerFileJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let id = try journal.begin(owner: owner)
    let selected = try journal.withDirectory(id, owner: owner) { directory in
      let file = directory.appendingPathComponent(UUID().uuidString + ".png")
      if fault == "symlink" {
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: source)
      } else {
        try FileManager.default.copyItem(at: source, to: file)
      }
      if fault == "unexpected-file" {
        try bytes.write(to: directory.appendingPathComponent("protected.txt"))
      }
      return file
    }
    if fault == "future-record" {
      let digest = try Data.sortedJSON(owner.id).sha256Hex
      let file = root.appendingPathComponent(
        "ListBannerPreparation/receipts/\(digest)/\(id.uuidString).json")
      var object = try #require(
        JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
      object["version"] = 2
      try JSONSerialization.data(withJSONObject: object).write(to: file)
    }
    #expect(throws: (any Error).self) {
      try journal.discard(
        id,
        owner: fault == "foreign-owner"
          ? AccountRef(id: AccountID(userID: "SYNTHETIC-other"), sessionGeneration: 1) : owner)
    }
    #expect(try journal.pendingIDs() == [id])
    #expect(FileManager.default.fileExists(atPath: selected.path))
    #expect(try Data(contentsOf: source) == bytes)
    if fault != "foreign-owner" {
      #expect(
        try ListBannerFileJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
          .retryPending()
          == 1)
    }
  }
}
