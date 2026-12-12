public import Foundation
public import RoostIdentity
public import RoostMedia
import SwiftData

public enum UploadRecordError: Error, Sendable, Equatable {
  /// The session was replaced or the account is being removed; its uploads are not recorded.
  case superseded
}

/// Durable upload records for every account (MEDIA-07), one SwiftData row per account and task.
/// A write from an older session, or after the account began removal, is refused, and the rows
/// leave with the account.
public struct UploadManifestStore: UploadManifestStoring {
  private let persistence: PersistenceActor
  public init(persistence: PersistenceActor) { self.persistence = persistence }

  public func manifest(task: UUID, owner: AccountRef) async throws -> UploadManifest? {
    try await persistence.uploadManifest(task: task, owner: owner)
  }
  public func save(_ manifest: UploadManifest) async throws {
    try await persistence.saveUploadManifest(manifest)
  }
  public func remove(task: UUID, owner: AccountRef) async throws {
    try await persistence.removeUploadManifest(task: task, owner: owner)
  }
  public func acknowledge(_ result: UploadResult) async throws {
    try await persistence.acknowledgeUpload(result)
  }
  public func manifests(owner: AccountRef) async throws -> [UploadManifest] {
    try await persistence.uploadManifests(owner: owner)
  }
}

extension PersistenceActor {
  /// Bumped when the stored manifest's meaning changes; other versions read as absent.
  static let uploadManifestFormat = 1

  private func validateUploadOwner(_ owner: AccountRef) throws {
    try Task.checkCancellation()
    guard owner.sessionGeneration >= (uploadGenerations[owner.id] ?? 0) else {
      throw UploadRecordError.superseded
    }
    let key = owner.id.storageKey
    var descriptor = FetchDescriptor<AccountRecord>(
      predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    guard let row = try modelContext.fetch(descriptor).first, !row.pendingRemoval else {
      throw UploadRecordError.superseded
    }
    uploadGenerations[owner.id] = owner.sessionGeneration
  }

  private func uploadRows(_ account: AccountID) throws -> [UploadTaskRecord] {
    let key = account.storageKey
    return try modelContext.fetch(
      FetchDescriptor(
        predicate: #Predicate<UploadTaskRecord> { $0.accountKey == key },
        sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.taskID)]))
  }

  /// Rows for one task: the unique key makes this one row, but a stray duplicate is still seen.
  private func uploadRows(_ account: AccountID, task: UUID) throws -> [UploadTaskRecord] {
    let key = account.storageKey
    return try modelContext.fetch(
      FetchDescriptor(
        predicate: #Predicate<UploadTaskRecord> { $0.accountKey == key && $0.taskID == task },
        sortBy: [SortDescriptor(\.createdAt)]))
  }

  private func decodeUpload(_ row: UploadTaskRecord, account: AccountID)
    -> UploadManifest?
  {
    guard row.formatVersion == Self.uploadManifestFormat,
      let manifest = try? JSONDecoder().decode(UploadManifest.self, from: row.manifest),
      manifest.task == row.taskID, manifest.owner.id == account
    else { return nil }
    return manifest
  }

  private func commitUploads() throws {
    do { try modelContext.saveRecordingFailure() } catch {
      modelContext.rollback()
      throw error
    }
  }

  func uploadManifest(task: UUID, owner: AccountRef) throws -> UploadManifest? {
    try validateUploadOwner(owner)
    return try uploadRows(owner.id, task: task).first.flatMap {
      decodeUpload($0, account: owner.id)
    }
  }

  func saveUploadManifest(_ manifest: UploadManifest) throws {
    try validateUploadOwner(manifest.owner)
    let data = try JSONEncoder().encode(manifest)
    // Checked before inserting: a unique constraint alone would silently upsert.
    if let row = try uploadRows(manifest.owner.id, task: manifest.task).first {
      row.formatVersion = Self.uploadManifestFormat
      row.manifest = data
      row.createdAt = manifest.createdAt
      row.updatedAt = manifest.updatedAt
    } else {
      modelContext.insert(
        UploadTaskRecord(
          taskID: manifest.task, accountKey: manifest.owner.id.storageKey,
          formatVersion: Self.uploadManifestFormat, manifest: data,
          createdAt: manifest.createdAt, updatedAt: manifest.updatedAt))
    }
    try commitUploads()
  }

  func removeUploadManifest(task: UUID, owner: AccountRef) throws {
    try validateUploadOwner(owner)
    let rows = try uploadRows(owner.id, task: task)
    guard !rows.isEmpty else { return }
    for row in rows { modelContext.delete(row) }
    try commitUploads()
  }

  /// Compare and delete in one actor turn, so an old acknowledgment cannot erase a newer task.
  func acknowledgeUpload(_ result: UploadResult) throws {
    try validateUploadOwner(result.owner)
    guard let row = try uploadRows(result.owner.id, task: result.task).first,
      let manifest = decodeUpload(row, account: result.owner.id), manifest.confirms(result)
    else { return }
    modelContext.delete(row)
    try commitUploads()
  }

  func uploadManifests(owner: AccountRef) throws -> [UploadManifest] {
    try validateUploadOwner(owner)
    return try uploadRows(owner.id).compactMap { decodeUpload($0, account: owner.id) }
  }

  /// Part of a draft save/delete transaction; the caller commits both changes together.
  /// Unknown upload formats are preserved rather than treated as this build's receipts.
  func deleteUploadRows(forDraftAttachments tasks: Set<UUID>, owner: AccountRef) throws {
    guard !tasks.isEmpty else { return }
    try validateUploadOwner(owner)
    let key = owner.id.storageKey
    let rows: [UploadTaskRecord]
    if tasks.count == 1, let task = tasks.first {
      rows = try modelContext.fetch(
        FetchDescriptor<UploadTaskRecord>(
          predicate: #Predicate { $0.accountKey == key && $0.taskID == task }))
    } else if tasks.count <= 64 {
      let taskIDs = Array(tasks)
      rows = try modelContext.fetch(
        FetchDescriptor<UploadTaskRecord>(
          predicate: #Predicate { $0.accountKey == key && taskIDs.contains($0.taskID) }))
    } else {
      rows = try modelContext.fetch(
        FetchDescriptor<UploadTaskRecord>(predicate: #Predicate { $0.accountKey == key }))
    }
    for row in rows where tasks.contains(row.taskID) {
      guard decodeUpload(row, account: owner.id) != nil else { continue }
      modelContext.delete(row)
    }
  }

  /// A removed account's uploads are never resumed for a later sign-in.
  func deleteUploadRowsForRemovedAccount(_ account: AccountID) throws {
    for row in try uploadRows(account) { modelContext.delete(row) }
  }
}
