public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// Account-scoped custom timeline sources persisted in SwiftData. Every read and write checks
/// the captured `AccountRef` session generation and account liveness.
public struct CustomTimelineSourceStore: CustomTimelineSourceStoring {
  private let persistence: PersistenceActor

  public init(persistence: PersistenceActor) {
    self.persistence = persistence
  }

  public func list(owner: AccountRef) async throws -> [CustomTimelineSource] {
    try await persistence.listCustomTimelineSources(owner: owner)
  }

  public func source(id: UUID, owner: AccountRef) async throws -> CustomTimelineSource? {
    try await persistence.readCustomTimelineSource(id: id, owner: owner)
  }

  @discardableResult
  public func save(_ source: CustomTimelineSource, owner: AccountRef) async throws
    -> CustomTimelineSource
  {
    try await persistence.saveCustomTimelineSource(source, owner: owner)
  }

  public func setPinned(id: UUID, pinned: Bool, owner: AccountRef) async throws
    -> CustomTimelineSource
  {
    try await persistence.updateCustomTimelineSource(id: id, owner: owner) { existing in
      var updated = existing
      updated.pinnedToHome = pinned
      updated.updatedAt = Date()
      return updated
    }
  }

  public func rename(id: UUID, title: String, owner: AccountRef) async throws
    -> CustomTimelineSource
  {
    let cleanTitle = try CustomTimelineSourceValidator.validatedTitle(title)
    return try await persistence.updateCustomTimelineSource(id: id, owner: owner) { existing in
      var updated = existing
      updated.title = cleanTitle
      updated.updatedAt = Date()
      return updated
    }
  }

  public func delete(id: UUID, owner: AccountRef) async throws {
    try await persistence.deleteCustomTimelineSource(id: id, owner: owner)
  }

  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    try await persistence.retainCustomTimelineSources(accounts)
  }
}

extension PersistenceActor {
  private func customTimelineRows(_ account: AccountID) throws -> [CustomTimelineSourceRecord] {
    let key = account.storageKey
    return try modelContext.fetch(
      FetchDescriptor(predicate: #Predicate<CustomTimelineSourceRecord> { $0.accountKey == key }))
  }

  private func decodeCustomTimelineRow(
    _ row: CustomTimelineSourceRecord, expectedAccount: AccountID
  ) -> CustomTimelineSource? {
    guard row.formatVersion == 1, row.accountKey == expectedAccount.storageKey,
      let decoded = try? JSONDecoder().decode(CustomTimelineSource.self, from: row.payload),
      decoded.id == row.sourceID, decoded.account == expectedAccount,
      CustomTimelineOperationPolicy.isPermittedReadOperation(
        id: decoded.operationID, name: decoded.operationName)
    else { return nil }
    return decoded
  }

  func listCustomTimelineSources(owner: AccountRef) throws -> [CustomTimelineSource] {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    return try customTimelineRows(owner.id)
      .compactMap { decodeCustomTimelineRow($0, expectedAccount: owner.id) }
      .sorted { lhs, rhs in
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
      }
  }

  func readCustomTimelineSource(id: UUID, owner: AccountRef) throws -> CustomTimelineSource? {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    let key = owner.id.storageKey
    var descriptor = FetchDescriptor<CustomTimelineSourceRecord>(
      predicate: #Predicate { $0.accountKey == key && $0.sourceID == id })
    descriptor.fetchLimit = 1
    guard let row = try modelContext.fetch(descriptor).first else { return nil }
    return decodeCustomTimelineRow(row, expectedAccount: owner.id)
  }

  func saveCustomTimelineSource(_ source: CustomTimelineSource, owner: AccountRef) throws
    -> CustomTimelineSource
  {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    guard source.account == owner.id else { throw CustomTimelineSourceError.wrongAccount }
    guard
      CustomTimelineOperationPolicy.isPermittedReadOperation(
        id: source.operationID, name: source.operationName)
    else {
      throw CustomTimelineSourceError.writeOperationForbidden
    }
    let cleanTitle = try CustomTimelineSourceValidator.validatedTitle(source.title)
    var normalized = source
    normalized.title = cleanTitle
    let rows = try customTimelineRows(owner.id)
    let existing = rows.first { $0.sourceID == normalized.id }
    if existing == nil, rows.count >= CustomTimelineSource.maximumSourcesPerAccount {
      throw CustomTimelineSourceError.sourceLimitReached
    }
    do {
      let payload = try JSONEncoder().encode(normalized)
      if let existing {
        existing.formatVersion = 1
        existing.payload = payload
        existing.updatedAt = normalized.updatedAt
      } else {
        modelContext.insert(
          CustomTimelineSourceRecord(
            sourceID: normalized.id,
            accountKey: owner.id.storageKey,
            formatVersion: 1,
            payload: payload,
            createdAt: normalized.createdAt,
            updatedAt: normalized.updatedAt))
      }
      try modelContext.saveRecordingFailure()
      return normalized
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func updateCustomTimelineSource(
    id: UUID, owner: AccountRef,
    mutate: (CustomTimelineSource) throws -> CustomTimelineSource
  ) throws -> CustomTimelineSource {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    let key = owner.id.storageKey
    var descriptor = FetchDescriptor<CustomTimelineSourceRecord>(
      predicate: #Predicate { $0.accountKey == key && $0.sourceID == id })
    descriptor.fetchLimit = 1
    guard let row = try modelContext.fetch(descriptor).first,
      let current = decodeCustomTimelineRow(row, expectedAccount: owner.id)
    else {
      throw CustomTimelineSourceError.notFound
    }
    let updated = try mutate(current)
    do {
      row.payload = try JSONEncoder().encode(updated)
      row.updatedAt = updated.updatedAt
      try modelContext.saveRecordingFailure()
      return updated
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func deleteCustomTimelineSource(id: UUID, owner: AccountRef) throws {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    let key = owner.id.storageKey
    let rows = try modelContext.fetch(
      FetchDescriptor<CustomTimelineSourceRecord>(
        predicate: #Predicate { $0.accountKey == key && $0.sourceID == id }))
    guard !rows.isEmpty else { return }
    do {
      for row in rows { modelContext.delete(row) }
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func deleteCustomTimelineSourceRowsForRemovedAccount(_ account: AccountID) throws {
    for row in try customTimelineRows(account) {
      modelContext.delete(row)
    }
  }

  func retainCustomTimelineSources(_ accounts: Set<AccountID>) throws {
    var keys = Set(accounts.map(\.storageKey))
    // Never delete custom timeline sources belonging to an account that is currently registered
    // (and not pending removal) inside the same SwiftData database, even if a caller passes a
    // stale account snapshot sampled prior to a same-ID re-login.
    let registeredRows = try modelContext.fetch(FetchDescriptor<AccountRecord>())
    for row in registeredRows where !row.pendingRemoval {
      keys.insert(row.key)
    }
    // Count first so a sweep with nothing orphaned hydrates and deletes no rows.
    // Fetch and delete row-by-row instead of `delete(model:where:)` so a subsequent rollback
    // cannot leave user data partially deleted outside the transaction.
    let kept = Array(keys)
    let orphaned = #Predicate<CustomTimelineSourceRecord> { !kept.contains($0.accountKey) }
    let rows = try modelContext.fetch(FetchDescriptor(predicate: orphaned))
    guard !rows.isEmpty else { return }
    do {
      for row in rows { modelContext.delete(row) }
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }
}
