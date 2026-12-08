import Foundation
import RoostDomain
import RoostIdentity
import RoostShare
import Testing
import UniformTypeIdentifiers

@testable import RoostPersistence

struct SharedDraftImporterTests {
  @Test(.timeLimit(.minutes(1)))
  func selectedNativeReceiptsImportWithoutConsumingOtherShares() async throws {
    let fixture = try await fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let owner = try await install("100001", store: fixture.persistence)
    let other = try share(fixture.inbox, text: "Other share", images: 1, at: 1_700_000_000)
    let mine = try share(fixture.inbox, text: "Own receipt", images: 1, at: 1_700_000_001)
    let damaged = fixture.inbox.root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
    let importer = SharedDraftImporter(
      inbox: fixture.inbox, drafts: fixture.drafts, attachments: fixture.attachments,
      selectedItems: [mine.id])
    #expect(await importer.importPending(into: owner) == ShareImportReport(imported: [mine.id]))
    #expect(try await fixture.drafts.drafts(owner: owner).drafts.map(\.id) == [mine.id])
    #expect(fixture.attachmentFiles.count == 1)
    #expect(fixture.inbox.pending(only: [other.id]).items == [other])
    #expect(FileManager.default.fileExists(atPath: damaged.path))
    #expect(await importer.importPending(into: owner) == ShareImportReport())
    #expect(fixture.inbox.pending(only: [other.id]).items == [other])
  }

  private let pixel = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
  )!

  private func install(_ id: String, store: PersistenceActor) async throws -> AccountRef {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: 1)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }

  private struct Fixture {
    let root: URL
    let inbox: ShareInbox
    let drafts: DraftStore
    let attachments: AttachmentStore
    let importer: SharedDraftImporter
    let persistence: PersistenceActor
    var attachmentFiles: [String] {
      let base = root.appendingPathComponent("drafts/roost-attachments-v1")
      let names = FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String]
      return (names ?? []).filter {
        var directory: ObjCBool = false
        _ = unsafe FileManager.default.fileExists(
          atPath: base.appendingPathComponent($0).path, isDirectory: &directory)
        return !directory.boolValue
      }
    }
  }

  private func fixture() async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "SharedDraftImporterTests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let persistence = try await PersistenceActor.open(inMemory: true)
    let inbox = ShareInbox(container: root.appendingPathComponent("group"))
    let drafts = DraftStore(persistence: persistence)
    let attachments = AttachmentStore(root: root.appendingPathComponent("drafts"))
    return Fixture(
      root: root, inbox: inbox, drafts: drafts, attachments: attachments,
      importer: SharedDraftImporter(inbox: inbox, drafts: drafts, attachments: attachments),
      persistence: persistence)
  }

  private func share(
    _ inbox: ShareInbox, text: String, link: String? = nil, images: Int = 0, at time: TimeInterval
  ) throws -> SharedItem {
    let staging = try inbox.stage()
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".png")
    try pixel.write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    let attachments = try (0..<images).map {
      try inbox.copy(source, typeIdentifier: UTType.png.identifier, index: $0, into: staging)
    }
    return try inbox.commit(
      staging, text: text, link: link.flatMap(URL.init(string:)), attachments: attachments,
      now: Date(timeIntervalSince1970: time))
  }

  @Test(.timeLimit(.minutes(1)))
  func test_STORAGE_05_sharesBecomeNewPostDraftsOfTheAccountThatImportsThem() async throws {
    let fixture = try await fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let owner = try await install("100001", store: fixture.persistence)
    let later = try share(fixture.inbox, text: "Only text", at: 1_700_000_100)
    let first = try share(
      fixture.inbox, text: "Look", link: "https://example.com/a", images: 2, at: 1_700_000_000)

    let report = await fixture.importer.importPending(into: owner)
    #expect(report == ShareImportReport(imported: [first.id, later.id]))
    #expect(fixture.inbox.pending().items.isEmpty)
    let drafts = try await fixture.drafts.drafts(owner: owner).drafts
    #expect(drafts.map(\.id) == [later.id, first.id])
    #expect(drafts.allSatisfy { $0.target == .newPost && $0.owner == owner.id })
    #expect(drafts.map(\.text) == ["Only text", "Look\nhttps://example.com/a"])
    let imported = try #require(drafts.last)
    #expect(imported.attachments.map(\.contentType) == ["image/png", "image/png"])
    #expect(imported.attachments.map(\.byteCount) == [pixel.count, pixel.count])
    for attachment in imported.attachments {
      #expect(
        try Data(contentsOf: try fixture.attachments.url(for: attachment, owner: owner.id))
          == pixel)
    }
    #expect(await fixture.importer.importPending(into: owner) == ShareImportReport())
  }

  @Test(.timeLimit(.minutes(1)))
  func aShareThatIsAlreadyADraftOnlyClearsTheInbox() async throws {
    let fixture = try await fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let owner = try await install("100001", store: fixture.persistence)
    let other = try await install("100002", store: fixture.persistence)
    // An earlier run saved these drafts but was ended before it removed the inbox entries.
    let mine = try share(fixture.inbox, text: "Mine", images: 1, at: 1_700_000_000)
    let theirs = try share(fixture.inbox, text: "Theirs", images: 1, at: 1_700_000_001)
    _ = try await fixture.drafts.save(
      Draft(id: mine.id, owner: owner.id, target: .newPost, text: "Mine, edited"), owner: owner)
    _ = try await fixture.drafts.save(
      Draft(id: theirs.id, owner: other.id, target: .newPost, text: "Theirs"), owner: other)

    #expect(await fixture.importer.importPending(into: owner) == ShareImportReport())
    #expect(fixture.inbox.pending().items.isEmpty)
    #expect(try await fixture.drafts.drafts(owner: owner).drafts.map(\.text) == ["Mine, edited"])
    #expect(try await fixture.drafts.drafts(owner: other).drafts.map(\.text) == ["Theirs"])
    #expect(fixture.attachmentFiles.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func sharesWaitWhenTheAccountIsGoneAndNewerOnesWaitForTheirBuild() async throws {
    let fixture = try await fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let item = try share(fixture.inbox, text: "Keep me", images: 1, at: 1_700_000_000)
    let future = fixture.inbox.root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: future, withIntermediateDirectories: true)
    try Data(#"{"version":2}"#.utf8).write(to: future.appendingPathComponent("item.json"))
    let damaged = fixture.inbox.root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)

    // An account that is not registered here, as while it is being removed.
    let gone = AccountRef(id: AccountID(userID: "100009"), sessionGeneration: 1)
    #expect(
      await fixture.importer.importPending(into: gone)
        == ShareImportReport(imported: [], kept: 2, discarded: 1))
    #expect(fixture.inbox.pending().items == [item])
    #expect(FileManager.default.fileExists(atPath: future.path))
    #expect(fixture.attachmentFiles.isEmpty)

    let owner = try await install("100001", store: fixture.persistence)
    #expect(
      await fixture.importer.importPending(into: owner)
        == ShareImportReport(imported: [item.id], kept: 1))
    #expect(fixture.attachmentFiles.count == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func sharedMessagesStayInInboxUntilAcknowledgedAndSkipWhenExcluded() async throws {
    let fixture = try await fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let owner = try await install("100001", store: fixture.persistence)

    let firstStage = try fixture.inbox.stage()
    let first = try fixture.inbox.commit(
      firstStage, text: "First DM", link: nil, attachments: [],
      destination: .message(conversationID: "conv-1"),
      now: Date(timeIntervalSince1970: 1_700_000_000))
    let secondStage = try fixture.inbox.stage()
    let second = try fixture.inbox.commit(
      secondStage, text: "Second DM", link: nil, attachments: [],
      destination: .message(conversationID: "conv-1"),
      now: Date(timeIntervalSince1970: 1_700_000_010))

    // When chat is unavailable, message shares stay durably in the inbox untouched.
    let excluded = await fixture.importer.importPending(into: owner, includeMessages: false)
    #expect(excluded == ShareImportReport())
    #expect(fixture.inbox.pending().items.map(\.id) == [first.id, second.id])

    // Importing message shares does not delete them before explicit acknowledgement.
    let imported = await fixture.importer.importPending(into: owner, includeMessages: true)
    #expect(
      imported.messages == [
        PendingSharedMessage(id: first.id, conversationID: "conv-1", text: "First DM"),
        PendingSharedMessage(id: second.id, conversationID: "conv-1", text: "Second DM"),
      ])
    #expect(fixture.inbox.pending().items.map(\.id) == [first.id, second.id])

    // Acknowledging the first item leaves the second durably in the inbox.
    fixture.importer.acknowledgeSharedMessage(first.id)
    #expect(fixture.inbox.pending().items.map(\.id) == [second.id])
    fixture.importer.acknowledgeSharedMessage(second.id)
    #expect(fixture.inbox.pending().items.isEmpty)
  }
}
