import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// Account-scoped filter rules (SETTINGS-08): the local list and verified external bundles, one
/// row per source. Writes check the captured account and session like other preferences.
public struct FilterRuleStore: FilterRuleStoring {
  public static let localSource = FilterRuleSource.local.id
  private let persistence: PersistenceActor
  private let encodeLocal: @Sendable ([FilterRule]) throws -> Data
  private let encodeBundle: @Sendable (VerifiedFilterBundle) throws -> Data

  public init(persistence: PersistenceActor) {
    self.init(
      persistence: persistence,
      encodeLocal: { try JSONEncoder().encode($0) },
      encodeBundle: { try JSONEncoder().encode($0) })
  }

  init(
    persistence: PersistenceActor,
    encodeLocal: @escaping @Sendable ([FilterRule]) throws -> Data,
    encodeBundle: @escaping @Sendable (VerifiedFilterBundle) throws -> Data
  ) {
    self.persistence = persistence
    self.encodeLocal = encodeLocal
    self.encodeBundle = encodeBundle
  }

  public func read(owner: AccountRef) async throws -> StoredFilterRules {
    try await persistence.readFilterRules(owner: owner)
  }
  @concurrent
  public func saveLocal(_ rules: [FilterRule], owner: AccountRef) async throws {
    guard rules.allSatisfy({ $0.source == .local }) else {
      throw FilterRuleStoreError.invalidSource
    }
    let payload = try encodeLocal(rules)
    try await persistence.writeFilterRules(payload, source: Self.localSource, owner: owner)
  }
  @concurrent
  public func saveBundle(_ bundle: VerifiedFilterBundle, owner: AccountRef) async throws {
    let source = bundle.manifest.source.id
    guard source != Self.localSource, !source.hasPrefix(KeywordFilterScope.sourcePrefix),
      source != HardLaborFilterList.sourceID,
      bundle.rules.allSatisfy({ $0.source == bundle.manifest.source })
    else { throw FilterRuleStoreError.invalidSource }
    let payload = try encodeBundle(bundle)
    try await persistence.writeFilterRules(payload, source: source, owner: owner)
  }
  public func removeBundle(_ source: String, owner: AccountRef) async throws {
    guard source != Self.localSource, !source.hasPrefix(KeywordFilterScope.sourcePrefix),
      source != HardLaborFilterList.sourceID
    else {
      throw FilterRuleStoreError.invalidSource
    }
    try await persistence.deleteFilterRules(source: source, owner: owner)
  }

  public func saveKeywords(
    _ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef
  ) async throws {
    try await persistence.writeKeywords(list, scope: scope, owner: owner)
  }

  public func saveHardLabor(_ list: HardLaborFilterList, owner: AccountRef) async throws {
    try await persistence.writeHardLabor(list, owner: owner)
  }
}

extension PersistenceActor {
  private func filterRows(_ account: AccountID) throws -> [FilterRuleRecord] {
    let key = account.storageKey
    return try modelContext.fetch(
      FetchDescriptor(
        predicate: #Predicate<FilterRuleRecord> { $0.accountKey == key }))
  }

  func readFilterRules(owner: AccountRef) throws -> StoredFilterRules {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    var local: [FilterRule] = []
    var bundles: [VerifiedFilterBundle] = []
    var unreadable: [String] = []
    var keywords: [KeywordFilterScope: KeywordFilterList] = [:]
    var hardLabor = HardLaborFilterList.initial
    let rows = try filterRows(owner.id).sorted {
      $0.sourceID.utf8.lexicographicallyPrecedes($1.sourceID.utf8)
    }
    for row in rows {
      if row.sourceID == HardLaborFilterList.sourceID {
        guard row.formatVersion == 2, row.key == owner.id.storageKey + ":" + row.sourceID,
          let list = try? JSONDecoder().decode(HardLaborFilterList.self, from: row.payload)
        else {
          // A row this version cannot read keeps the filter off rather than guessing.
          hardLabor = .disabled
          unreadable.append(row.sourceID)
          continue
        }
        hardLabor = list
        continue
      }
      if row.sourceID.hasPrefix(KeywordFilterScope.sourcePrefix) {
        guard row.formatVersion == 2, row.key == owner.id.storageKey + ":" + row.sourceID,
          let scope = KeywordFilterScope.allCases.first(where: { $0.sourceID == row.sourceID }),
          let list = try? JSONDecoder().decode(KeywordFilterList.self, from: row.payload)
        else {
          unreadable.append(row.sourceID)
          continue
        }
        keywords[scope] = list
        continue
      }
      guard row.formatVersion == 1, row.key == owner.id.storageKey + ":" + row.sourceID else {
        unreadable.append(row.sourceID)
        continue
      }
      if row.sourceID == FilterRuleStore.localSource {
        guard let rules = try? JSONDecoder().decode([FilterRule].self, from: row.payload) else {
          unreadable.append(row.sourceID)
          continue
        }
        local = rules
      } else {
        guard let bundle = try? JSONDecoder().decode(VerifiedFilterBundle.self, from: row.payload),
          bundle.manifest.source.id == row.sourceID
        else {
          unreadable.append(row.sourceID)
          continue
        }
        bundles.append(bundle)
      }
    }
    return StoredFilterRules(
      local: local, bundles: bundles, unreadableSources: unreadable, keywords: keywords,
      hardLabor: hardLabor)
  }

  func writeKeywords(_ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef) throws
  {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    // Preserve both future formats and malformed payloads, just as an unreadable global row.
    for row in try filterRows(owner.id) where row.sourceID == scope.sourceID {
      guard row.formatVersion == 2,
        (try? JSONDecoder().decode(KeywordFilterList.self, from: row.payload)) != nil
      else { throw FilterRuleStoreError.unsupportedVersion }
    }
    try writeFilterRules(
      JSONEncoder().encode(list), source: scope.sourceID, owner: owner, formatVersion: 2)
  }

  func writeHardLabor(_ list: HardLaborFilterList, owner: AccountRef) throws {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    for row in try filterRows(owner.id) where row.sourceID == HardLaborFilterList.sourceID {
      guard row.formatVersion == 2,
        (try? JSONDecoder().decode(HardLaborFilterList.self, from: row.payload)) != nil
      else { throw FilterRuleStoreError.unsupportedVersion }
    }
    try writeFilterRules(
      JSONEncoder().encode(list), source: HardLaborFilterList.sourceID, owner: owner,
      formatVersion: 2)
  }

  func writeFilterRules(
    _ payload: Data, source: String, owner: AccountRef, formatVersion: Int = 1
  ) throws {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    let key = owner.id.storageKey + ":" + source
    let existing = try filterRows(owner.id).filter { $0.sourceID == source }
    guard existing.count <= 1 else { throw PersistenceError.changed }
    do {
      if let row = existing.first {
        guard row.formatVersion == formatVersion else {
          throw FilterRuleStoreError.unsupportedVersion
        }
        guard row.key == key else { throw PersistenceError.changed }
        row.payload = payload
        row.revision = UUID()
        row.updatedAt = Date()
      } else {
        modelContext.insert(
          FilterRuleRecord(
            key: key, accountKey: owner.id.storageKey, sourceID: source,
            formatVersion: formatVersion,
            payload: payload, revision: UUID(), updatedAt: Date()))
      }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func deleteFilterRules(source: String, owner: AccountRef) throws {
    try validatePreferenceScope(.account(owner.id), owner: owner)
    let rows = try filterRows(owner.id).filter { $0.sourceID == source }
    guard rows.allSatisfy({ $0.formatVersion == 1 }) else {
      throw FilterRuleStoreError.unsupportedVersion
    }
    do {
      for row in rows { modelContext.delete(row) }
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func deleteFilterRuleRowsForRemovedAccount(_ account: AccountID) throws {
    for row in try filterRows(account) { modelContext.delete(row) }
  }
}
