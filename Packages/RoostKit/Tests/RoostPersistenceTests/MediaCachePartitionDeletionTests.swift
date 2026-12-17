import Foundation
import RoostIdentity
import RoostMedia
import Testing

@testable import RoostPersistence

struct MediaCachePartitionDeletionTests {
  private let ownerA = AccountRef(id: AccountID(userID: "acct-a"), sessionGeneration: 1)
  private let ownerB = AccountRef(id: AccountID(userID: "acct-b"), sessionGeneration: 1)
  private let base = Date(timeIntervalSince1970: 1_760_000_000)

  @Test func clearAndRetainIsolateAccountsAndPublicScopeAcrossReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let cache = try MediaDiskCache(persistence: database, root: root, clock: { base })

    let keyPub = MediaByteKey(scope: .publicResource, resource: "r1", variant: "orig")
    let keyA = MediaByteKey(scope: .account(ownerA.id), resource: "r1", variant: "orig")
    let keyB = MediaByteKey(scope: .account(ownerB.id), resource: "r1", variant: "orig")
    try await cache.store(Data("public".utf8), for: keyPub)
    try await cache.store(Data("secret-a".utf8), for: keyA, owner: ownerA)
    try await cache.store(Data("secret-b".utf8), for: keyB, owner: ownerB)

    // Clearing public scope leaves both account scopes untouched.
    try await cache.clear(scope: .publicResource)
    #expect(try await cache.load(keyPub) == nil)
    #expect(try await cache.load(keyA, owner: ownerA)?.data == Data("secret-a".utf8))
    #expect(try await cache.load(keyB, owner: ownerB)?.data == Data("secret-b".utf8))

    // retainAccounts([ownerB]) removes ownerA's index and files while preserving ownerB.
    try await cache.retainAccounts([ownerB.id])
    RoostCacheDatabase.close(root: root)
    MediaIndexActor.resetForTesting(root: root)
    let reopened = try MediaDiskCache(persistence: database, root: root, clock: { base })
    #expect(try await reopened.load(keyA, owner: ownerA) == nil)
    #expect(try await reopened.load(keyB, owner: ownerB)?.data == Data("secret-b".utf8))
    let nsA = keyA.namespaceDigest
    let dirA = root.appendingPathComponent("roost-media-v1/\(nsA)", isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: dirA.path))
  }

  @Test func recoversLeftoverRetiredDirectoriesAndRejectsSymlinks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let cache = try MediaDiskCache(persistence: database, root: root, clock: { base })

    let mediaRoot = root.appendingPathComponent("roost-media-v1", isDirectory: true)
    let leftover = mediaRoot.appendingPathComponent(
      MediaCacheFiles.retiredDirectoryPrefix + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: leftover.appendingPathComponent("old.blob"))

    let cleaned = try await cache.cleanup(force: true)
    #expect(cleaned.removedOrphans == 1)
    #expect(!FileManager.default.fileExists(atPath: leftover.path))

    // Symlinked namespace directory is rejected on clear.
    let outside = root.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let keep = outside.appendingPathComponent("keep.txt")
    try Data("keep".utf8).write(to: keep)
    let nsA = MediaByteKey(scope: .account(ownerA.id), resource: "", variant: "").namespaceDigest
    let link = mediaRoot.appendingPathComponent(nsA)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    await #expect(throws: MediaCacheError.unsafePath) {
      try await cache.clear(scope: .account(ownerA.id), owner: ownerA)
    }
    #expect(try String(contentsOf: keep, encoding: .utf8) == "keep")
  }
}
