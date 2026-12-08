import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// Persists account-scoped and device-scoped preferences separately so removing an account clears
/// its preferences without touching device preferences (such as tab bar layout or appearance).
/// Unknown future schema versions and unreadable payloads are surfaced as issues rather than
/// silently overwritten with defaults.
public struct PreferenceStore: PreferenceStoring {
  private let persistence: PersistenceActor
  public init(persistence: PersistenceActor) { self.persistence = persistence }
  public func synchronize(_ owner: AccountRef) async {
    await persistence.synchronizePreferences(owner)
  }
  public func read(_ scope: PreferenceScope, owner: AccountRef? = nil) async throws
    -> PreferenceSnapshot
  {
    try await persistence.readPreferences(scope, owner: owner)
  }
  public func write(
    _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef? = nil
  ) async throws -> PreferenceSnapshot {
    try await persistence.writePreference(value, key: key, scope: scope, owner: owner)
  }
  public func removeAccount(_ owner: AccountRef) async throws {
    try await persistence.removeAccountPreferences(owner)
  }
  public func apply(
    _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef? = nil
  )
    async throws -> PreferenceSnapshot
  {
    try await persistence.applyPreferences(values, expected: expected, owner: owner)
  }
}

extension PersistenceActor {
  /// Validate every field and revision before mutating; no suspension can split the commit.
  func applyPreferences(
    _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?
  )
    throws -> PreferenceSnapshot
  {
    let scope = expected.scope
    try validatePreferenceScope(scope, owner: owner)
    let rows = try preferenceRows(scope)
    let before = preferenceSnapshot(scope, rows: rows)
    var normalized: [PreferenceKey: String] = [:]
    for (key, raw) in values {
      guard PreferenceGroup.portableKeys.contains(key), key.accepts(scope),
        let value = key.normalized(raw)
      else {
        throw PreferenceError.invalidValue
      }
      normalized[key] = value
      guard before.canWrite(key), rows.filter({ $0.name == key.rawValue }).count <= 1,
        before.revisions[key] == expected.revisions[key], before.value(key) == expected.value(key)
      else { throw PreferenceError.changed }
    }
    var next = before.values
    var revisions = before.revisions
    do {
      for (key, value) in normalized {
        let payload = try JSONEncoder().encode(value)
        let revision = UUID()
        if let row = rows.first(where: { $0.name == key.rawValue }) {
          guard row.key == scope.storageKey + ":" + key.rawValue else {
            throw PreferenceError.changed
          }
          row.payload = payload
          row.revision = revision
        } else {
          let row = PreferenceRecord(
            key: scope.storageKey + ":" + key.rawValue,
            scope: scope.storageKey, name: key.rawValue, formatVersion: 1, payload: payload)
          row.revision = revision
          modelContext.insert(row)
        }
        next[key] = value
        revisions[key] = revision
      }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
      return PreferenceSnapshot(
        scope: scope, values: next,
        issues: before.issues.filter { values[$0.key] == nil }, revisions: revisions)
    } catch {
      modelContext.rollback()
      throw error
    }
  }
  func synchronizePreferences(_ owner: AccountRef) {
    if owner.sessionGeneration > (preferenceGenerations[owner.id] ?? 0) {
      preferenceGenerations[owner.id] = owner.sessionGeneration
    }
  }
  func validatePreferenceScope(_ scope: PreferenceScope, owner: AccountRef?) throws {
    try Task.checkCancellation()
    switch scope {
    case .device: guard owner == nil else { throw PreferenceError.wrongScope }
    case .account(let id):
      guard let owner, owner.id == id else { throw PreferenceError.wrongScope }
      guard owner.sessionGeneration >= (preferenceGenerations[id] ?? 0) else {
        throw PreferenceError.superseded
      }
      let accountKey = id.storageKey
      var descriptor = FetchDescriptor<AccountRecord>(
        predicate: #Predicate { $0.key == accountKey })
      descriptor.fetchLimit = 1
      guard let row = try modelContext.fetch(descriptor).first, !row.pendingRemoval else {
        throw PreferenceError.superseded
      }
      synchronizePreferences(owner)
    }
  }
  private func preferenceRows(_ scope: PreferenceScope) throws -> [PreferenceRecord] {
    let key = scope.storageKey
    return try modelContext.fetch(
      FetchDescriptor(predicate: #Predicate<PreferenceRecord> { $0.scope == key }))
  }
  func readPreferences(_ scope: PreferenceScope, owner: AccountRef?) throws -> PreferenceSnapshot {
    try validatePreferenceScope(scope, owner: owner)
    return preferenceSnapshot(scope, rows: try preferenceRows(scope))
  }
  private func preferenceSnapshot(_ scope: PreferenceScope, rows: [PreferenceRecord])
    -> PreferenceSnapshot
  {
    var values = Dictionary(
      uniqueKeysWithValues: PreferenceKey.allCases.filter { $0.accepts(scope) }.map {
        ($0, $0.defaultValue)
      })
    var issues: [PreferenceIssue] = []
    var revisions: [PreferenceKey: UUID] = [:]
    for row in rows {
      guard let key = PreferenceKey(rawValue: row.name), key.accepts(scope) else { continue }
      revisions[key] = row.revision
      guard row.formatVersion == 1 else {
        issues.append(PreferenceIssue(key: key, reason: .unsupportedVersion))
        continue
      }
      guard row.key == scope.storageKey + ":" + key.rawValue,
        let saved = try? JSONDecoder().decode(String.self, from: row.payload),
        let value = key.normalized(saved)
      else {
        issues.append(PreferenceIssue(key: key, reason: .invalidValue))
        continue
      }
      values[key] = value
    }
    return PreferenceSnapshot(scope: scope, values: values, issues: issues, revisions: revisions)
  }
  func writePreference(
    _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?
  ) throws -> PreferenceSnapshot {
    try validatePreferenceScope(scope, owner: owner)
    guard key.accepts(scope) else { throw PreferenceError.wrongScope }
    guard let value = key.normalized(value) else { throw PreferenceError.invalidValue }
    var rows = try preferenceRows(scope)
    guard rows.filter({ $0.name == key.rawValue }).count <= 1 else { throw PreferenceError.changed }
    if let current = rows.first(where: { $0.name == key.rawValue }), current.formatVersion != 1 {
      throw PreferenceError.unsupportedVersion
    }
    do {
      let payload = try JSONEncoder().encode(value)
      if let row = rows.first(where: { $0.name == key.rawValue }) {
        guard row.key == scope.storageKey + ":" + key.rawValue else {
          throw PreferenceError.changed
        }
        row.payload = payload
        row.revision = UUID()
      } else {
        let row = PreferenceRecord(
          key: scope.storageKey + ":" + key.rawValue,
          scope: scope.storageKey, name: key.rawValue, formatVersion: 1, payload: payload)
        modelContext.insert(row)
        rows.append(row)
      }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
    // The committed rows are already in memory; the snapshot is built from them, not reread.
    return preferenceSnapshot(scope, rows: rows)
  }
  func deletePreferenceRowsForRemovedAccount(_ account: AccountID) throws {
    for row in try preferenceRows(.account(account)) { modelContext.delete(row) }
  }
  func removeAccountPreferences(_ owner: AccountRef) throws {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    let rows = try preferenceRows(.account(owner.id))
    do {
      for row in rows { modelContext.delete(row) }
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }
}
