import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct CustomTimelineSourceStoreTests {
  @Test @MainActor func sourcesStayIsolatedPerAccountSurviveReopenAndDeleteOnAccountRemoval()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("custom-sources.store")
    let database = try await PersistenceActor.open(url: url)
    let first = try await install("1001", store: database, generation: 2)
    let second = try await install("1002", store: database, generation: 1)
    let store = CustomTimelineSourceStore(persistence: database)

    let candidateURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticStore01/SearchTimeline?variables=%7B%22rawQuery%22%3A%22swift%22%7D"
      ))
    let candidate = try CustomTimelineSourceValidator.parseCandidate(
      method: "GET", url: candidateURL)
    let sourceA = try CustomTimelineSource(
      account: first.id, title: "Swift Feed", candidate: candidate, pinnedToHome: true)
    let sourceB = try CustomTimelineSource(
      account: second.id, title: "Second Account Feed", candidate: candidate, pinnedToHome: false)

    try await store.save(sourceA, owner: first)
    try await store.save(sourceB, owner: second)

    // Wrong account or stale generation cannot write or read.
    await #expect(throws: CustomTimelineSourceError.wrongAccount) {
      try await store.save(sourceA, owner: second)
    }
    await #expect(throws: PreferenceError.superseded) {
      _ = try await store.list(owner: AccountRef(id: first.id, sessionGeneration: 1))
    }

    // Reopen persistence and verify isolation, rename, and pin toggle.
    let reopenedDB = try await PersistenceActor.open(url: url)
    let reopened = CustomTimelineSourceStore(persistence: reopenedDB)
    #expect(try await reopened.list(owner: first).map(\.title) == ["Swift Feed"])
    #expect(try await reopened.list(owner: second).map(\.title) == ["Second Account Feed"])

    let renamed = try await reopened.rename(id: sourceA.id, title: "Swift 6 Feed", owner: first)
    #expect(renamed.title == "Swift 6 Feed")
    let unpinned = try await reopened.setPinned(id: sourceA.id, pinned: false, owner: first)
    #expect(!unpinned.pinnedToHome)

    // Removing the first account purges its custom timeline sources while keeping the second's.
    let metadata = try #require(
      try await reopenedDB.loadAccounts().accounts.first { $0.registration.id == first.id })
    let removal = try await reopenedDB.beginRemoval(account: first.id, expected: metadata.revision)
    try await reopenedDB.completeRemoval(account: first.id, expected: removal.revision)

    let returning = try await install("1001", store: reopenedDB, generation: 3)
    #expect(try await reopened.list(owner: returning).isEmpty)
    #expect(try await reopened.list(owner: second).map(\.id) == [sourceB.id])
  }

  @Test func prunePersistentHistoryDeletesOldTransactionsOnFileBackedStore() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("history-prune.store")
    let database = try await PersistenceActor.open(url: url)
    let account = try await install("2001", store: database, generation: 1)
    let store = CustomTimelineSourceStore(persistence: database)
    let candidateURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticStore02/SearchTimeline?variables=%7B%22rawQuery%22%3A%22prune%22%7D"
      ))
    let candidate = try CustomTimelineSourceValidator.parseCandidate(
      method: "GET", url: candidateURL)
    for index in 0..<5 {
      let source = try CustomTimelineSource(
        account: account.id, title: "Feed \(index)", candidate: candidate, pinnedToHome: false)
      try await store.save(source, owner: account)
    }

    let beforeCount = try await database.persistentHistoryTransactionCount()
    #expect(beforeCount > 0)

    try await database.prunePersistentHistory(olderThan: Date().addingTimeInterval(60))
    let afterCount = try await database.persistentHistoryTransactionCount()
    #expect(afterCount < beforeCount)
  }

  @Test func retainCustomTimelineSourcesDeletesOrphansWithoutBatchDelete() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("retain-sources.store")
    let database = try await PersistenceActor.open(url: url)
    let kept = try await install("3001", store: database, generation: 1)
    let orphan = try await install("3002", store: database, generation: 1)
    let store = CustomTimelineSourceStore(persistence: database)
    let candidateURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticStore03/SearchTimeline?variables=%7B%22rawQuery%22%3A%22retain%22%7D"
      ))
    let candidate = try CustomTimelineSourceValidator.parseCandidate(
      method: "GET", url: candidateURL)
    try await store.save(
      try CustomTimelineSource(
        account: kept.id, title: "Kept", candidate: candidate, pinnedToHome: false),
      owner: kept)
    try await store.save(
      try CustomTimelineSource(
        account: orphan.id, title: "Orphan", candidate: candidate, pinnedToHome: false),
      owner: orphan)

    // Mark orphan pendingRemoval and retain only `kept`.
    let orphanMeta = try #require(
      try await database.loadAccounts().accounts.first { $0.registration.id == orphan.id })
    _ = try await database.beginRemoval(account: orphan.id, expected: orphanMeta.revision)
    try await store.retainAccounts([kept.id])

    #expect(try await store.list(owner: kept).map(\.title) == ["Kept"])
    // Verify orphan row is gone from SwiftData even before completeRemoval.
    let remaining = try await database.totalCustomTimelineSourceRowCount()
    #expect(remaining == 1)
  }

  private func install(_ id: String, store: PersistenceActor, generation: UInt64 = 1)
    async throws -> AccountRef
  {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: generation)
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
}
