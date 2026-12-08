import Foundation
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct PersistenceTests {
  @Test func aBrokenDurableStoreIsPreservedRatherThanSilentlyRecreated() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("broken.store")
    let original = Data("synthetic-invalid-durable-store".utf8)
    try original.write(to: url)
    await #expect(throws: (any Error).self) { try await PersistenceActor.open(url: url) }
    #expect(try Data(contentsOf: url) == original)
  }

  private func metadata(_ id: String, context: UUID = UUID(), generation: UInt64 = 1)
    -> AccountMetadata
  {
    let account = AccountID(userID: id)
    return AccountMetadata(
      registration: AccountRegistration(id: account, loginContextID: context, displayName: id),
      credential: CredentialRef(
        account: AccountRef(id: account, sessionGeneration: generation), audience: .xWeb,
        mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1))
  }

  private func install(_ value: AccountMetadata, into store: PersistenceActor) async throws {
    try await store.beginLogin(
      account: value.registration.id, contextID: value.registration.loginContextID)
    try await store.installLogin(value)
    try await store.commitLogin(contextID: value.registration.loginContextID)
    try await store.finishLoginCleanup(contextID: value.registration.loginContextID)
  }

  @Test @MainActor func test_STORAGE_01_rebuiltRowsStillPointAtTheSameXAccount() async throws {
    // Two stores stand in for a rebuilt database; each assigns its own local row identity.
    let original = try await PersistenceActor.open(inMemory: true)
    let rebuilt = try await PersistenceActor.open(inMemory: true)
    let value = metadata("90071992547409931234")
    try await install(value, into: original)
    try await install(value, into: rebuilt)
    let before = try #require(try await original.recordID(for: value.registration.id))
    let after = try #require(try await rebuilt.recordID(for: value.registration.id))
    #expect(before != after)
    let pointer = ActiveAccountPointer.inMemory()
    try pointer.write(value.registration.id)
    let restored = try #require(pointer.read())
    let rows = try await rebuilt.loadAccounts().accounts
    #expect(rows.map(\.registration.id) == [restored])
    #expect(rows.first?.credential.account.id == restored)
    #expect(rows.first?.registration.loginContextID == value.registration.loginContextID)
  }

  @Test func preparedAndInstalledLoginsRollBackWithoutTouchingAnotherAccount() async throws {
    let store = try await PersistenceActor.open(inMemory: true)
    let first = metadata("synthetic-a")
    let other = metadata("synthetic-b")
    try await install(first, into: store)
    try await install(other, into: store)
    let replacement = metadata("synthetic-a", generation: 2)
    try await store.beginLogin(
      account: first.registration.id, contextID: replacement.registration.loginContextID)
    #expect(try await store.pendingLogins().first?.phase == .prepared)
    try await store.installLogin(replacement)
    #expect(try await store.pendingLogins().first?.phase == .installed)
    try await store.rollbackLogin(contextID: replacement.registration.loginContextID)
    let result = try await store.loadAccounts()
    let recovered = try #require(
      result.accounts.first { $0.registration.id == first.registration.id })
    #expect(recovered.registration == first.registration)
    #expect(recovered.credential == first.credential)
    #expect(recovered.vaultVersion == first.vaultVersion)
    #expect(recovered.revision != first.revision)
    #expect(result.accounts.first { $0.registration.id == other.registration.id } == other)
    #expect(try await store.pendingLogins().isEmpty)
  }

  @Test func aCommittedLoginCannotBeRolledBackAndRetainsCleanupOwnership() async throws {
    let store = try await PersistenceActor.open(inMemory: true)
    let first = metadata("synthetic-a")
    try await install(first, into: store)
    let next = metadata("synthetic-a", generation: 2)
    try await store.beginLogin(
      account: next.registration.id, contextID: next.registration.loginContextID)
    try await store.installLogin(next)
    try await store.commitLogin(contextID: next.registration.loginContextID)
    let pending = try #require(try await store.pendingLogins().first)
    #expect(pending.previousContextID == first.registration.loginContextID)
    #expect(pending.phase == .committed)
    await #expect(throws: PersistenceError.self) {
      try await store.rollbackLogin(contextID: next.registration.loginContextID)
    }
    #expect(try await store.loadAccounts().accounts == [next])
  }

  @Test func newAccountRollbackRemovesOnlyItsProvisionalRecord() async throws {
    let store = try await PersistenceActor.open(inMemory: true)
    let value = metadata("synthetic-new")
    try await store.beginLogin(
      account: value.registration.id, contextID: value.registration.loginContextID)
    try await store.installLogin(value)
    try await store.rollbackLogin(contextID: value.registration.loginContextID)
    #expect(try await store.loadAccounts().accounts.isEmpty)
  }

  @Test func fileStoreAndRecoveryJournalSurviveReopening() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("account.store")
    let value = metadata("00090071992547409931234")
    let store = try await PersistenceActor.open(url: url)
    try await store.beginLogin(
      account: value.registration.id, contextID: value.registration.loginContextID)
    try await store.installLogin(value)
    let reopened = try await PersistenceActor.open(url: url)
    #expect(try await reopened.loadAccounts().accounts == [value])
    #expect(try await reopened.pendingLogins().first?.phase == .installed)
    try await reopened.rollbackLogin(contextID: value.registration.loginContextID)
    #expect(try await reopened.loadAccounts().accounts.isEmpty)
  }

  @Test func removalIsDurableAndRequiresItsOwnMetadataVersion() async throws {
    let store = try await PersistenceActor.open(inMemory: true)
    let first = metadata("synthetic-a")
    let other = metadata("synthetic-b")
    try await install(first, into: store)
    try await install(other, into: store)
    let removal = try await store.beginRemoval(
      account: first.registration.id, expected: first.revision)
    #expect(try await store.pendingRemovals().first?.account == first.registration.id)
    await #expect(throws: PersistenceError.self) {
      try await store.completeRemoval(account: first.registration.id, expected: first.revision)
    }
    await #expect(throws: PersistenceError.self) {
      try await store.beginLogin(account: first.registration.id, contextID: UUID())
    }
    try await store.completeRemoval(account: first.registration.id, expected: removal.revision)
    #expect(try await store.loadAccounts().accounts == [other])
  }

  @Test @MainActor func test_SESSION_03_activePointerDoesNotRewriteAccountCollection() async throws
  {
    let storage = InMemoryAccountPointerStorage()
    let pointer = ActiveAccountPointer.inMemory(storage: storage)
    let store = try await PersistenceActor.open(inMemory: true)
    let first = metadata("synthetic-a")
    let second = metadata("synthetic-b")
    try await install(first, into: store)
    try await install(second, into: store)
    try pointer.write(first.registration.id)
    try pointer.write(second.registration.id)
    let reopenedPointer = ActiveAccountPointer.inMemory(storage: storage)
    #expect(reopenedPointer.read() == second.registration.id)
    #expect(try await store.loadAccounts().accounts == [first, second])
    storage.data = Data("corrupt".utf8)
    #expect(pointer.read() == nil)
    #expect(try await store.loadAccounts().accounts.count == 2)
  }

  @Test @MainActor func aCorruptRowIsQuarantinedWhileOtherAccountsRemainReadable() async throws {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let context = ModelContext(container)
    let broken = AccountRecord(AccountRowData(metadata("synthetic-broken")))
    broken.cookieRevision = "invalid-revision"
    context.insert(broken)
    let valid = metadata("synthetic-valid")
    context.insert(AccountRecord(AccountRowData(valid)))
    try context.save()
    let store = PersistenceActor(modelContainer: container)
    let result = try await store.loadAccounts()
    #expect(result.accounts == [valid])
    #expect(result.invalid.count == 1)
    #expect(result.invalid.first?.account == AccountID(userID: "synthetic-broken"))
  }

  @Test @MainActor func aCorruptUserIDCannotAliasAnotherAccount() async throws {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let context = ModelContext(container)
    let broken = AccountRecord(AccountRowData(metadata("synthetic-broken")))
    broken.userID = "synthetic-valid"
    context.insert(broken)
    let valid = metadata("synthetic-valid")
    context.insert(AccountRecord(AccountRowData(valid)))
    try context.save()
    let store = PersistenceActor(modelContainer: container)
    let result = try await store.loadAccounts()
    #expect(result.accounts == [valid])
    #expect(result.invalid.first?.account == AccountID(userID: "synthetic-broken"))
    #expect(AccountID(storageKey: "x.2:😀") == nil)
    #expect(AccountID(storageKey: AccountID(userID: "😀:001").storageKey)?.userID == "😀:001")
  }
  @Test func concurrentContainerRequestsKeepTheirStoresIndependent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let count = try await withThrowingTaskGroup(of: Int.self) { group in
      for index in 0..<12 {
        group.addTask {
          let store = try await PersistenceActor.open(
            url: root.appendingPathComponent("store-\(index).sqlite"))
          let value = metadata("factory-\(index)")
          try await install(value, into: store)
          #expect(try await store.loadAccounts().accounts == [value])
          return 1
        }
      }
      var completed = 0
      for try await value in group { completed += value }
      return completed
    }
    #expect(count == 12)
  }

  @Test @MainActor func fileBackedActiveAccountPointerSurvivesReopenAndClearsCleanly() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("active-account-v1.json")
    let otherFile = root.appendingPathComponent("other-run/active-account-v1.json")
    let first = AccountID(userID: "synthetic-a")
    let second = AccountID(userID: "synthetic-b")
    let pointer = ActiveAccountPointer.file(at: file)
    let isolated = ActiveAccountPointer.file(at: otherFile)
    #expect(pointer.read() == nil)
    try pointer.write(first)
    #expect(ActiveAccountPointer.file(at: file).read() == first)
    #expect(isolated.read() == nil)
    try pointer.write(second)
    #expect(ActiveAccountPointer.file(at: file).read() == second)
    try Data("corrupt".utf8).write(to: file, options: .atomic)
    #expect(ActiveAccountPointer.file(at: file).read() == nil)
    try pointer.write(nil)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(ActiveAccountPointer.file(at: file).read() == nil)
  }

  @Test @MainActor func inMemoryActiveAccountPointersRemainIsolatedAcrossFixtures() throws {
    let first = ActiveAccountPointer.inMemory()
    let second = ActiveAccountPointer.inMemory()
    let accountA = AccountID(userID: "synthetic-a")
    let accountB = AccountID(userID: "synthetic-b")
    try first.write(accountA)
    try second.write(accountB)
    #expect(first.read() == accountA)
    #expect(second.read() == accountB)
    try first.write(nil)
    #expect(first.read() == nil)
    #expect(second.read() == accountB)
  }

}

@Suite(.serialized) @MainActor struct UserDefaultsAccountPointerAdapterTests {
  private static let suiteName = "yes.computer.roost.tests.adapter"
  private static let key = "roost.active-account.adapter-test"

  @Test func userDefaultsAdapterRoundTripsClearsAndRejectsCorruptBytes() throws {
    let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
    defaults.removeObject(forKey: Self.key)
    defer { defaults.removeObject(forKey: Self.key) }
    let account = AccountID(userID: "synthetic-adapter")
    let pointer = ActiveAccountPointer(defaults: defaults, key: Self.key)
    #expect(pointer.read() == nil)
    try pointer.write(account)
    #expect(ActiveAccountPointer(defaults: defaults, key: Self.key).read() == account)
    defaults.set(Data("corrupt".utf8), forKey: Self.key)
    #expect(pointer.read() == nil)
    try pointer.write(nil)
    #expect(defaults.object(forKey: Self.key) == nil)
  }
}
