import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData
import Synchronization

/// Serialize submission before switching executors. The queue belongs to the database, so
/// separate windows cannot reorder a write and the read or session change that follows it.
final class PreferenceExecutionQueue: Sendable {
  private typealias Wait = @Sendable () async -> Void
  private struct State {
    var token: UInt64 = 0
    var tail: Wait?
  }
  private let state = Mutex(State())

  func submit<Value: Sendable>(
    _ operation: @escaping @Sendable () async -> Value
  ) -> Task<Value, Never> {
    state.withLock { state in
      state.token &+= 1
      let token = state.token
      let previous = state.tail
      // A direct call to the model executor can borrow the submitting thread for the fetch.
      let task = Task.detached(priority: Task.currentPriority) { [weak self] in
        await previous?()
        let result = await operation()
        self?.state.withLock { if $0.token == token { $0.tail = nil } }
        return result
      }
      state.tail = { _ = await task.value }
      return task
    }
  }
}

/// Persists account-scoped and device-scoped preferences separately so removing an account clears
/// its preferences without touching device preferences (such as tab bar layout or appearance).
/// Unknown future schema versions and unreadable payloads are surfaced as issues rather than
/// silently overwritten with defaults.
public struct PreferenceStore: PreferenceStoring {
  private let persistence: PersistenceActor
  private let onExecution: (@Sendable (Bool, TaskPriority) -> Void)?
  private let onSnapshotDecode: (@Sendable (PreferenceKey) -> Void)?

  public init(persistence: PersistenceActor) {
    self.persistence = persistence
    self.onExecution = nil
    self.onSnapshotDecode = nil
  }

  init(
    persistence: PersistenceActor,
    onExecution: (@Sendable (Bool, TaskPriority) -> Void)?,
    onSnapshotDecode: (@Sendable (PreferenceKey) -> Void)?
  ) {
    self.persistence = persistence
    self.onExecution = onExecution
    self.onSnapshotDecode = onSnapshotDecode
  }

  public func synchronize(_ owner: AccountRef) async {
    // Synchronization is a monotonic session fence even if the requesting view disappeared.
    await persistence.preferenceQueue.submit {
      await persistence.synchronizePreferences(owner, onExecution: onExecution)
    }.value
  }

  private func perform<Value: Sendable>(
    _ operation: @escaping @Sendable (isolated PersistenceActor) throws -> Value
  ) async throws -> Value {
    try Task.checkCancellation()
    let task = persistence.preferenceQueue.submit { () -> Result<Value, any Error> in
      do {
        try Task.checkCancellation()
        return .success(try await operation(persistence))
      } catch { return .failure(error) }
    }
    return try await withTaskCancellationHandler {
      try await task.value.get()
    } onCancel: {
      task.cancel()
    }
  }

  public func read(_ scope: PreferenceScope, owner: AccountRef? = nil) async throws
    -> PreferenceSnapshot
  {
    try await perform {
      try $0.readPreferences(
        scope, owner: owner, onExecution: onExecution, onSnapshotDecode: onSnapshotDecode)
    }
  }

  public func write(
    _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef? = nil
  ) async throws -> PreferenceSnapshot {
    try await perform {
      try $0.writePreference(
        value, key: key, scope: scope, owner: owner,
        onExecution: onExecution, onSnapshotDecode: onSnapshotDecode)
    }
  }

  public func removeAccount(_ owner: AccountRef) async throws {
    try await perform { try $0.removeAccountPreferences(owner, onExecution: onExecution) }
  }

  public func apply(
    _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef? = nil
  ) async throws -> PreferenceSnapshot {
    try await perform {
      try $0.applyPreferences(
        values, expected: expected, owner: owner,
        onExecution: onExecution, onSnapshotDecode: onSnapshotDecode)
    }
  }
}

extension PersistenceActor {
  /// Validate every field and revision before mutating; no suspension can split the commit.
  func applyPreferences(
    _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?,
    onExecution: (@Sendable (Bool, TaskPriority) -> Void)? = nil,
    onSnapshotDecode: (@Sendable (PreferenceKey) -> Void)? = nil
  )
    throws -> PreferenceSnapshot
  {
    onExecution?(Thread.isMainThread, Task.currentPriority)
    let scope = expected.scope
    try validatePreferenceScope(scope, owner: owner)
    let rows = try preferenceRows(scope)
    let before = try preferenceSnapshot(
      scope, rows: rows, checkCancellation: true, onSnapshotDecode: onSnapshotDecode)
    var rowsByName: [String: [PreferenceRecord]] = [:]
    rowsByName.reserveCapacity(rows.count)
    for row in rows {
      rowsByName[row.name, default: []].append(row)
    }
    var normalized: [PreferenceKey: String] = [:]
    normalized.reserveCapacity(values.count)
    for (key, raw) in values {
      try Task.checkCancellation()
      guard PreferenceGroup.portableKeys.contains(key), key.accepts(scope),
        let value = key.normalized(raw)
      else {
        throw PreferenceError.invalidValue
      }
      normalized[key] = value
      let matching = rowsByName[key.rawValue] ?? []
      guard before.canWrite(key), matching.count <= 1,
        before.revisions[key] == expected.revisions[key], before.value(key) == expected.value(key)
      else { throw PreferenceError.changed }
    }
    var next = before.values
    var revisions = before.revisions
    let encoder = JSONEncoder()
    do {
      for (key, value) in normalized {
        let payload = try encoder.encode(value)
        let revision = UUID()
        if let row = rowsByName[key.rawValue]?.first {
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

  func synchronizePreferences(
    _ owner: AccountRef,
    onExecution: (@Sendable (Bool, TaskPriority) -> Void)? = nil
  ) {
    onExecution?(Thread.isMainThread, Task.currentPriority)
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

  func readPreferences(
    _ scope: PreferenceScope, owner: AccountRef?,
    onExecution: (@Sendable (Bool, TaskPriority) -> Void)? = nil,
    onSnapshotDecode: (@Sendable (PreferenceKey) -> Void)? = nil
  ) throws -> PreferenceSnapshot {
    onExecution?(Thread.isMainThread, Task.currentPriority)
    try validatePreferenceScope(scope, owner: owner)
    return try preferenceSnapshot(
      scope, rows: try preferenceRows(scope), checkCancellation: true,
      onSnapshotDecode: onSnapshotDecode)
  }

  private func preferenceSnapshot(
    _ scope: PreferenceScope,
    rows: [PreferenceRecord],
    written: (key: PreferenceKey, value: String, revision: UUID)? = nil,
    checkCancellation: Bool = false,
    onSnapshotDecode: (@Sendable (PreferenceKey) -> Void)? = nil
  ) throws -> PreferenceSnapshot {
    var values = Dictionary(
      uniqueKeysWithValues: PreferenceKey.allCases.filter { $0.accepts(scope) }.map {
        ($0, $0.defaultValue)
      })
    var issues: [PreferenceIssue] = []
    var revisions: [PreferenceKey: UUID] = [:]
    let decoder = JSONDecoder()
    for row in rows {
      if checkCancellation { try Task.checkCancellation() }
      guard let key = PreferenceKey(rawValue: row.name), key.accepts(scope) else { continue }
      if let written, key == written.key { continue }
      revisions[key] = row.revision
      guard row.formatVersion == 1 else {
        issues.append(PreferenceIssue(key: key, reason: .unsupportedVersion))
        continue
      }
      guard row.key == scope.storageKey + ":" + key.rawValue else {
        issues.append(PreferenceIssue(key: key, reason: .invalidValue))
        continue
      }
      onSnapshotDecode?(key)
      guard let saved = try? decoder.decode(String.self, from: row.payload),
        let value = key.normalized(saved)
      else {
        issues.append(PreferenceIssue(key: key, reason: .invalidValue))
        continue
      }
      values[key] = value
    }
    if let written {
      values[written.key] = written.value
      revisions[written.key] = written.revision
    }
    if checkCancellation { try Task.checkCancellation() }
    return PreferenceSnapshot(scope: scope, values: values, issues: issues, revisions: revisions)
  }

  func writePreference(
    _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?,
    onExecution: (@Sendable (Bool, TaskPriority) -> Void)? = nil,
    onSnapshotDecode: (@Sendable (PreferenceKey) -> Void)? = nil
  ) throws -> PreferenceSnapshot {
    onExecution?(Thread.isMainThread, Task.currentPriority)
    try validatePreferenceScope(scope, owner: owner)
    guard key.accepts(scope) else { throw PreferenceError.wrongScope }
    guard let normalizedValue = key.normalized(value) else { throw PreferenceError.invalidValue }
    let rows = try preferenceRows(scope)
    var existingRow: PreferenceRecord?
    for row in rows where row.name == key.rawValue {
      guard existingRow == nil else { throw PreferenceError.changed }
      existingRow = row
    }
    if let existingRow {
      guard existingRow.formatVersion == 1 else { throw PreferenceError.unsupportedVersion }
      guard existingRow.key == scope.storageKey + ":" + key.rawValue else {
        throw PreferenceError.changed
      }
    }
    let revision = UUID()
    do {
      let payload = try JSONEncoder().encode(normalizedValue)
      if let existingRow {
        existingRow.payload = payload
        existingRow.revision = revision
      } else {
        let row = PreferenceRecord(
          key: scope.storageKey + ":" + key.rawValue,
          scope: scope.storageKey, name: key.rawValue, formatVersion: 1, payload: payload)
        row.revision = revision
        modelContext.insert(row)
      }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
    // The committed rows are already in memory; reuse the validated value for the written key
    // while still decoding and validating every untouched row into the returned snapshot.
    return try preferenceSnapshot(
      scope, rows: rows,
      written: (key: key, value: normalizedValue, revision: revision),
      checkCancellation: false,
      onSnapshotDecode: onSnapshotDecode)
  }

  func deletePreferenceRowsForRemovedAccount(_ account: AccountID) throws {
    for row in try preferenceRows(.account(account)) { modelContext.delete(row) }
  }

  func removeAccountPreferences(
    _ owner: AccountRef,
    onExecution: (@Sendable (Bool, TaskPriority) -> Void)? = nil
  ) throws {
    onExecution?(Thread.isMainThread, Task.currentPriority)
    try validatePreferenceScope(.account(owner.id), owner: owner)
    let rows = try preferenceRows(.account(owner.id))
    do {
      for row in rows { modelContext.delete(row) }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }
}
