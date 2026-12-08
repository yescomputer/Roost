#if os(iOS)
  import Foundation
  import RoostIdentity
  import Testing

  @testable import RoostPersistence

  #if targetEnvironment(simulator)
    @Suite(.disabled("Requires physical iOS file protection attributes; Simulator omits the key"))
  #endif
  struct IOSDataProtectionTests {
    private func directory() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      // An unprotected parent makes these assertions detect missing explicit protection.
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.none], ofItemAtPath: root.path)
      return root
    }

    private func protection(_ url: URL) throws -> FileProtectionType {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      let raw = try #require(
        attributes[.protectionKey] as? String,
        "File protection must be observable on a physical device")
      return FileProtectionType(rawValue: raw)
    }

    @Test(arguments: [true, false])
    func cacheCreationAndReplacementKeepDeclaredProtection(durable: Bool) throws {
      let root = try directory()
      defer { try? FileManager.default.removeItem(at: root) }
      let file = root.appendingPathComponent("page.snapshot")
      let writer = AtomicCacheFile()
      try writer.write(Data("first".utf8), to: file, durable: durable)
      #expect(try protection(file) == .completeUntilFirstUserAuthentication)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.none], ofItemAtPath: file.path)
      try writer.write(Data("replacement".utf8), to: file, durable: durable)
      #expect(try protection(file) == .completeUntilFirstUserAuthentication)
      #expect(try Data(contentsOf: file) == Data("replacement".utf8))
    }

    @Test func copiedDraftAttachmentsReceiveProtectionWithoutChangingTheSource() throws {
      let root = try directory()
      defer { try? FileManager.default.removeItem(at: root) }
      let source = root.appendingPathComponent("source.bin")
      let bytes = Data("synthetic-attachment".utf8)
      try bytes.write(to: source)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.none], ofItemAtPath: source.path)
      let owner = AccountID(userID: "synthetic-protection-owner")
      let store = AttachmentStore(root: root.appendingPathComponent("drafts"))
      let attachment = try store.importFile(from: source, owner: owner, contentType: nil)
      let copy = try store.url(for: attachment, owner: owner)
      #expect(
        try protection(copy.deletingLastPathComponent()) == .completeUntilFirstUserAuthentication)
      #expect(try protection(copy) == .completeUntilFirstUserAuthentication)
      #expect(try protection(source) == .none)
      #expect(try Data(contentsOf: copy) == bytes)
      #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func durableDatabaseDirectoryAndStoreReceiveDeclaredProtection() async throws {
      let root = try directory()
      defer { try? FileManager.default.removeItem(at: root) }
      let directory = root.appendingPathComponent("database")
      let file = directory.appendingPathComponent("roost.store")
      let store = try await PersistenceActor.open(url: file)
      try await store.beginLogin(account: AccountID(userID: "synthetic-owner"), contextID: UUID())
      #expect(try protection(directory) == .completeUntilFirstUserAuthentication)
      #expect(try protection(file) == .completeUntilFirstUserAuthentication)
      for suffix in ["-wal", "-shm"] {
        let companion = URL(fileURLWithPath: file.path + suffix)
        if FileManager.default.fileExists(atPath: companion.path) {
          #expect(try protection(companion) == .completeUntilFirstUserAuthentication)
        }
      }
    }
  }
#endif
