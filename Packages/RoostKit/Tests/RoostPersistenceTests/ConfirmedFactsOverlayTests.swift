import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

@Suite("ConfirmedFactsStore and overlayRevision rejection")
struct ConfirmedFactsOverlayTests {
  @Test("Missing overlay file rejects page snapshot with non-zero overlayRevision")
  func missingOverlayRejectsPageSnapshot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-confirmed-facts-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let owner = AccountRef(id: AccountID(userID: "777"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let loadTicket = try await store.begin(.refresh, binding: binding)
    let row = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "saved-row"), sortIndex: "1",
      content: .item(.user(UserIdentity(userID: "777"))))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([row])], cursors: [:]),
        issues: []),
      ticket: loadTicket,
      lease: RequestLease(
        credential: CredentialRef(
          account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: loadTicket.generation),
      now: Date())
    let archive = try await store.archive(binding)

    let cache = try TimelineFileCache(root: root)
    await cache.synchronizeAccount(owner)
    // Record a confirmed deletion so overlay revision becomes 1.
    try await cache.savePostDeletion(PostIdentity(postID: "p-deleted"), owner: owner)
    let ticket = try await cache.prepareWrite(query: query, owner: owner)
    try await cache.write(archive, ticket: ticket)

    // Verify normal read succeeds and directory has backup exclusion set.
    let initial = try await cache.read(query: query, owner: owner)
    guard case .hit = initial else {
      Issue.record("Expected hit before removing overlay file")
      return
    }
    let cacheDir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    #expect(
      try cacheDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

    // Remove the overlay base + journal files while leaving the page snapshot on disk.
    let accountDir = cacheDir.appendingPathComponent(
      try Data.sortedJSON(owner.id).sha256Hex, isDirectory: true)
    for name in ["confirmations.overlay", "confirmations.journal"] {
      let file = accountDir.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: file.path) {
        try FileManager.default.removeItem(at: file)
      }
    }

    // Reopen fresh cache: snapshot has overlayRevision == 1, fresh overlay has revision == 0 -> must reject!
    await cache.close()
    let reopened = try TimelineFileCache(root: root)
    await reopened.synchronizeAccount(owner)
    let result = try await reopened.read(query: query, owner: owner)
    guard case .miss(.absent) = result else {
      Issue.record("Expected .miss(.absent) when overlay file is missing, got \(result)")
      return
    }
    let cleaned = try await reopened.cleanup(force: true)
    #expect(cleaned.removedFiles == 1)
  }
}
