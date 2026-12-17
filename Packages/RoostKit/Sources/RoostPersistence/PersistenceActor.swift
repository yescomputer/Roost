public import Foundation
import RoostDomain
public import RoostIdentity
public import SwiftData
import Synchronization

public enum PersistenceError: Error, Sendable {
  case corruptRecord, changed, transactionInProgress, invalidPhase, missingTransaction
}

@ModelActor
public actor PersistenceActor {
  #if DEBUG
    var draftActorEntry: (@Sendable (Bool) -> Void)?
    var draftNeighborScan: (@Sendable () -> Void)?
    func recordDraftActorEntry() { draftActorEntry?(Thread.isMainThread) }
    func recordDraftNeighborScan() { draftNeighborScan?() }
    private var publicationCommitBoundary: (@Sendable () throws -> Void)?
    func setPublicationCommitBoundary(_ action: @escaping @Sendable () throws -> Void) {
      publicationCommitBoundary = action
    }
    func checkPublicationCommitBoundary() throws { try publicationCommitBoundary?() }
    func persistentHistoryTransactionCount() throws -> Int {
      guard databaseFileURL != nil else { return 0 }
      return try modelContext.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>()).count
    }
    func totalCustomTimelineSourceRowCount() throws -> Int {
      try modelContext.fetchCount(FetchDescriptor<CustomTimelineSourceRecord>())
    }
  #else
    func recordDraftActorEntry() {}
    func recordDraftNeighborScan() {}
    func checkPublicationCommitBoundary() throws {}
  #endif
  nonisolated let preferenceQueue = PreferenceExecutionQueue()
  var preferenceGenerations: [AccountID: UInt64] = [:]
  var draftGenerations: [AccountID: UInt64] = [:]
  // Shared by all windows. A process restart drops this lease; durable item journals still
  // forbid replaying a create whose outcome is unknown.
  var threadRuns: [UUID: ThreadRunGrant] = [:]
  var uploadGenerations: [AccountID: UInt64] = [:]
  var searchGenerations: [AccountID: UInt64] = [:]
  private var readingPersistence: ReadingPersistenceActor?
  private var readingCreation: Task<ReadingPersistenceActor, any Error>?
  private var readingDatabaseInstance: RoostReadingDatabase?
  private var retiredWorkloadGenerations: [AccountID: UInt64] = [:]
  private nonisolated let associatedCacheRoots = Mutex<Set<URL>>([])

  nonisolated func registerCacheRoot(_ root: URL) {
    associatedCacheRoots.withLock { _ = $0.insert(root.standardizedFileURL) }
  }

  /// Exact store file URL of the file-backed SwiftData store, or `nil` for in-memory stores.
  package nonisolated var databaseFileURL: URL? {
    guard let config = modelContainer.configurations.first, !config.isStoredInMemoryOnly else {
      return nil
    }
    return config.url.standardizedFileURL
  }

  /// Opens (or creates) the dedicated SQLite reading database (`roost-reading.sqlite` beside
  /// `databaseFileURL`, or an isolated in-memory queue for in-memory test stores).
  func readingDatabase() throws -> RoostReadingDatabase {
    if let existing = readingDatabaseInstance { return existing }
    let created: RoostReadingDatabase
    if let dbURL = databaseFileURL {
      created = try RoostReadingDatabase.shared(root: dbURL.deletingLastPathComponent())
    } else {
      created = try RoostReadingDatabase.inMemory()
    }
    readingDatabaseInstance = created
    return created
  }

  private func existingReadingDatabase() throws -> RoostReadingDatabase? {
    if let existing = readingDatabaseInstance { return existing }
    guard let dbURL = databaseFileURL else { return nil }
    return try RoostReadingDatabase.existing(root: dbURL.deletingLastPathComponent())
  }

  func readingWorker() async throws -> ReadingPersistenceActor {
    if let readingPersistence { return readingPersistence }
    if let inFlight = readingCreation {
      return try await inFlight.value
    }
    let db = try readingDatabase()
    let retired = retiredWorkloadGenerations
    let task = Task<ReadingPersistenceActor, any Error> { [weak self] in
      let value = ReadingPersistenceActor(database: db, persistence: self)
      await value.configure(retired: retired)
      return value
    }
    readingCreation = task
    let value = try await task.value
    while true {
      let latestRetired = retiredWorkloadGenerations
      await value.configure(retired: latestRetired)
      if latestRetired == retiredWorkloadGenerations { break }
    }
    readingPersistence = value
    readingCreation = nil
    return value
  }

  func activeAccountSnapshot() throws -> (
    accounts: Set<AccountID>, generations: [AccountID: UInt64]
  ) {
    var accounts: Set<AccountID> = []
    var generations: [AccountID: UInt64] = [:]
    for row in try modelContext.fetch(FetchDescriptor<AccountRecord>()) where !row.pendingRemoval {
      guard let provider = Provider(rawValue: row.provider), !row.userID.isEmpty else { continue }
      let account = AccountID(provider: provider, userID: row.userID)
      accounts.insert(account)
      if let gen = UInt64(row.generation) {
        generations[account] = max(generations[account] ?? 0, gen)
      }
    }
    return (accounts, generations)
  }

  /// Step 2 of the reentrant cross-database account removal protocol for `roost-reading.sqlite`.
  /// Never auto-rebuilds on corruption so `pendingRemoval` stays preserved.
  package func removeReadingData(account: AccountID, retiredGeneration: UInt64) async throws {
    if let db = try existingReadingDatabase() {
      try db.removeAccount(account: account, retiredGeneration: retiredGeneration)
    }
    await readingPersistence?.prepareRemoval(account, generation: retiredGeneration)
  }

  /// Clears the temporary reading-database removal fence after the main account row is deleted or
  /// when a user re-logs in.
  package func clearReadingFence(account: AccountID, installedGeneration: UInt64? = nil) async {
    try? existingReadingDatabase()?.clearAccountFence(account: account)
    if let gen = installedGeneration {
      retiredWorkloadGenerations.removeValue(forKey: account)
      await readingPersistence?.noteAccountInstalled(account, generation: gen)
    }
  }
  private static func isOnMainThread() -> Bool { Thread.isMainThread }

  @concurrent
  public static func open(url: URL? = nil, inMemory: Bool = false) async throws -> PersistenceActor
  {
    try await open(url: url, inMemory: inMemory, onOpening: nil)
  }

  @concurrent
  static func open(
    url: URL? = nil, inMemory: Bool = false, onOpening: (@Sendable (Bool) -> Void)?
  ) async throws -> PersistenceActor {
    let container = try await makeContainer(url: url, inMemory: inMemory) {
      onOpening?(Self.isOnMainThread())
    }
    onOpening?(Self.isOnMainThread())
    let actor = PersistenceActor(modelContainer: container)
    await actor.configure()
    return actor
  }

  static func makeContainer(
    url: URL? = nil, inMemory: Bool = false, onMake: (@Sendable () -> Void)? = nil
  ) async throws -> ModelContainer {
    try await DatabaseContainerFactory.shared.make(url: url, inMemory: inMemory, onMake: onMake)
  }

  private func configure() { modelContext.autosaveEnabled = false }

  private func save() throws {
    do { try modelContext.saveRecordingFailure() } catch {
      modelContext.rollback()
      throw error
    }
  }

  private func accountRow(_ account: AccountID) throws -> AccountRecord? {
    let key = account.storageKey
    var descriptor = FetchDescriptor<AccountRecord>(
      predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    return try modelContext.fetch(descriptor).first
  }

  private func journal(_ contextID: UUID) throws -> LoginJournalRecord {
    let descriptor = FetchDescriptor<LoginJournalRecord>(
      predicate: #Predicate { $0.contextID == contextID })
    guard let row = try modelContext.fetch(descriptor).first else {
      throw PersistenceError.missingTransaction
    }
    return row
  }

  /// The local row identity; nothing outside this store refers to it.
  func recordID(for account: AccountID) throws -> UUID? { try accountRow(account)?.recordID }

  public func loadAccounts() throws -> AccountLoadBatch {
    let rows = try modelContext.fetch(FetchDescriptor<AccountRecord>())
    var valid: [AccountMetadata] = []
    var invalid: [InvalidStoredAccount] = []
    for row in rows {
      if let metadata = try? AccountRowData(row).metadata() {
        valid.append(metadata)
      } else {
        let account = AccountID(storageKey: row.key)
        invalid.append(
          InvalidStoredAccount(
            recordID: row.recordID, account: account, contextID: row.contextID,
            revision: row.revision))
      }
    }
    return AccountLoadBatch(
      accounts: valid.sorted { $0.registration.id.userID < $1.registration.id.userID },
      invalid: invalid)
  }

  public func beginLogin(account: AccountID, contextID: UUID) throws {
    guard !account.userID.isEmpty else { throw PersistenceError.corruptRecord }
    let pending = try modelContext.fetch(FetchDescriptor<LoginJournalRecord>())
    guard
      !pending.contains(where: {
        $0.contextID == contextID
          || ($0.accountKey == account.storageKey
            && $0.phase != LoginCommitPhase.committed.rawValue)
      })
    else {
      throw PersistenceError.transactionInProgress
    }
    let previous = try accountRow(account)
    guard previous?.contextID != contextID else { throw PersistenceError.changed }
    guard previous?.pendingRemoval != true else { throw PersistenceError.transactionInProgress }
    let backup = try previous.map { try JSONEncoder().encode(AccountRowData($0)) }
    modelContext.insert(
      LoginJournalRecord(
        contextID: contextID, accountKey: account.storageKey,
        accountData: try JSONEncoder().encode(account), previous: backup))
    try save()
  }

  public func installLogin(_ metadata: AccountMetadata) throws {
    let contextID = metadata.registration.loginContextID
    let journal = try journal(contextID)
    guard journal.phase == LoginCommitPhase.prepared.rawValue else {
      throw PersistenceError.invalidPhase
    }
    let account = metadata.registration.id
    guard journal.accountKey == account.storageKey, metadata.credential.account.id == account,
      metadata.credential.audience == .xWeb, metadata.credential.mode == .cookie,
      metadata.credential.revision > 0, metadata.vaultVersion.revision > 0, !metadata.pendingRemoval
    else {
      throw PersistenceError.corruptRecord
    }
    let previous = try journal.previous.map {
      try JSONDecoder().decode(AccountRowData.self, from: $0)
    }
    let existing = try accountRow(account)
    guard existing?.revision == previous?.revision else { throw PersistenceError.changed }
    let data = AccountRowData(metadata)
    if let existing {
      existing.apply(data)
    } else {
      modelContext.insert(AccountRecord(data))
    }
    journal.installedRevision = metadata.revision
    journal.phase = LoginCommitPhase.installed.rawValue
    try save()
    retiredWorkloadGenerations.removeValue(forKey: metadata.registration.id)
    try? existingReadingDatabase()?.clearAccountFence(account: metadata.registration.id)
    let accountID = metadata.registration.id
    let newGen = metadata.credential.account.sessionGeneration
    for cacheRoot in associatedCacheRoots.withLock({ $0 }) {
      try? RoostCacheDatabase.clearAccountFence(root: cacheRoot, account: accountID)
      MediaIndexActor.shared(root: cacheRoot).noteInstalled(accountID, generation: newGen)
    }
  }

  public func commitLogin(contextID: UUID) throws {
    let journal = try journal(contextID)
    guard journal.phase == LoginCommitPhase.installed.rawValue else {
      throw PersistenceError.invalidPhase
    }
    let account = try JSONDecoder().decode(AccountID.self, from: journal.accountData)
    guard try accountRow(account)?.revision == journal.installedRevision else {
      throw PersistenceError.changed
    }
    journal.phase = LoginCommitPhase.committed.rawValue
    try save()
  }

  /// Moves metadata forward to a Cookie payload that the vault has already committed.
  /// Only the same login slot and vault incarnation may move, and only forwards.
  @discardableResult
  public func advanceCredential(
    account: AccountID, contextID: UUID, credential: CredentialRef, vaultVersion: CredentialVersion
  ) throws -> AccountMetadata {
    let journals = try modelContext.fetch(FetchDescriptor<LoginJournalRecord>())
    // A login in progress owns the row revision it backed up; its commit decides the slot.
    guard
      !journals.contains(where: {
        $0.accountKey == account.storageKey && $0.phase != LoginCommitPhase.committed.rawValue
      })
    else { throw PersistenceError.transactionInProgress }
    guard let row = try accountRow(account), !row.pendingRemoval, row.contextID == contextID
    else { throw PersistenceError.changed }
    let current = try AccountRowData(row).metadata()
    guard credential.account.id == account, credential.audience == .xWeb,
      credential.mode == .cookie,
      credential.account.sessionGeneration >= current.credential.account.sessionGeneration,
      credential.revision > current.credential.revision,
      vaultVersion.incarnation == current.vaultVersion.incarnation,
      vaultVersion.revision > current.vaultVersion.revision
    else { throw PersistenceError.changed }
    let next = AccountMetadata(
      registration: current.registration, credential: credential, vaultVersion: vaultVersion)
    row.apply(AccountRowData(next))
    try save()
    return next
  }

  /// Persists the latest observed display name and `@username` onto the account's durable
  /// registration so the account panel and recovery UI can identify the account even when timeline
  /// caches are empty or its session has expired.
  @discardableResult
  public func updateAccountIdentity(
    account: AccountID, displayName: String?, username: String?
  ) throws -> AccountMetadata? {
    let journals = try modelContext.fetch(FetchDescriptor<LoginJournalRecord>())
    guard
      !journals.contains(where: {
        $0.accountKey == account.storageKey && $0.phase != LoginCommitPhase.committed.rawValue
      })
    else { return nil }
    guard let row = try accountRow(account), !row.pendingRemoval else { return nil }
    let current = try AccountRowData(row).metadata()
    let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedHandle = username?.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
    let nextName =
      (trimmedName?.isEmpty == false ? trimmedName : nil) ?? current.registration.displayName
    let nextHandle =
      (trimmedHandle?.isEmpty == false ? trimmedHandle : nil) ?? current.registration.username
    guard
      nextName != current.registration.displayName || nextHandle != current.registration.username
    else { return current }
    var registration = current.registration
    registration.displayName = nextName
    registration.username = nextHandle
    let next = AccountMetadata(
      registration: registration, credential: current.credential,
      vaultVersion: current.vaultVersion)
    row.apply(AccountRowData(next))
    try save()
    return next
  }

  public func rollbackLogin(contextID: UUID) throws {
    let journal = try journal(contextID)
    guard let phase = LoginCommitPhase(rawValue: journal.phase), phase != .committed else {
      throw PersistenceError.invalidPhase
    }
    let account = try JSONDecoder().decode(AccountID.self, from: journal.accountData)
    if phase == .installed {
      guard let existing = try accountRow(account), existing.revision == journal.installedRevision
      else { throw PersistenceError.changed }
      if let backup = journal.previous {
        var previous = try JSONDecoder().decode(AccountRowData.self, from: backup)
        guard previous.key == account.storageKey else { throw PersistenceError.corruptRecord }
        previous.revision = UUID()
        existing.apply(previous)
      } else {
        modelContext.delete(existing)
      }
    }
    modelContext.delete(journal)
    try save()
  }

  public func pendingLogins() throws -> [PendingLoginCommit] {
    try modelContext.fetch(FetchDescriptor<LoginJournalRecord>()).map { row in
      guard let phase = LoginCommitPhase(rawValue: row.phase) else {
        throw PersistenceError.corruptRecord
      }
      let account = try JSONDecoder().decode(AccountID.self, from: row.accountData)
      guard row.accountKey == account.storageKey else { throw PersistenceError.corruptRecord }
      let previous = try row.previous.map {
        try JSONDecoder().decode(AccountRowData.self, from: $0)
      }
      return PendingLoginCommit(
        account: account, contextID: row.contextID, previousContextID: previous?.contextID,
        phase: phase)
    }
  }

  public func finishLoginCleanup(contextID: UUID) throws {
    let row = try journal(contextID)
    guard row.phase == LoginCommitPhase.committed.rawValue else {
      throw PersistenceError.invalidPhase
    }
    modelContext.delete(row)
    try save()
  }

  @discardableResult
  public func beginRemoval(account: AccountID, expected: UUID) async throws -> AccountRemovalPlan {
    guard let row = try accountRow(account), row.revision == expected else {
      throw PersistenceError.changed
    }
    guard let generation = UInt64(row.generation) else { throw PersistenceError.corruptRecord }
    let pending = try pendingLogins()
    guard !pending.contains(where: { $0.account == account }) else {
      throw PersistenceError.transactionInProgress
    }
    if !row.pendingRemoval {
      row.pendingRemoval = true
      row.revision = UUID()
      try save()
    }
    let plan = AccountRemovalPlan(
      account: account, contextID: row.contextID, revision: row.revision, generation: generation)
    retiredWorkloadGenerations[account] = generation
    try? existingReadingDatabase()?.setAccountFence(account: account, retiredGeneration: generation)
    await readingPersistence?.prepareRemoval(account, generation: generation)
    for cacheRoot in associatedCacheRoots.withLock({ $0 }) {
      MediaIndexActor.shared(root: cacheRoot).prepareRemoval(account, generation: generation)
    }
    return plan
  }

  public func pendingRemovals() throws -> [AccountRemovalPlan] {
    try modelContext.fetch(FetchDescriptor<AccountRecord>()).compactMap { row in
      guard row.pendingRemoval, let provider = Provider(rawValue: row.provider), !row.userID.isEmpty
      else { return nil }
      let account = AccountID(provider: provider, userID: row.userID)
      guard row.key == account.storageKey else { return nil }
      let generation = UInt64(row.generation) ?? 0
      return AccountRemovalPlan(
        account: account, contextID: row.contextID, revision: row.revision, generation: generation)
    }
  }

  public func completeRemoval(account: AccountID, expected: UUID) throws {
    guard let row = try accountRow(account), row.revision == expected, row.pendingRemoval else {
      throw PersistenceError.changed
    }
    try deletePreferenceRowsForRemovedAccount(account)
    try deleteFilterRuleRowsForRemovedAccount(account)
    try deleteCustomTimelineSourceRowsForRemovedAccount(account)
    try deleteDraftRowsForRemovedAccount(account)
    try deleteUploadRowsForRemovedAccount(account)
    try deleteSearchRowsForRemovedAccount(account)
    if let db = try existingReadingDatabase() {
      let generation = UInt64(row.generation) ?? 0
      try db.removeAccount(account: account, retiredGeneration: generation)
    }
    let removalGen = UInt64(row.generation) ?? 0
    for cacheRoot in associatedCacheRoots.withLock({ $0 }) {
      try? RoostCacheDatabase.removeAccount(
        root: cacheRoot, account: account, retiredGeneration: removalGen)
    }
    modelContext.delete(row)
    try save()
  }

  /// Removes SwiftData persistent history transactions older than `cutoff`. Roost does not consume
  /// persistent history, so unpruned history rows otherwise grow unboundedly on frequent writes.
  public func prunePersistentHistory(olderThan cutoff: Date) throws {
    guard databaseFileURL != nil else { return }
    try modelContext.deleteHistory(
      HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate { $0.timestamp < cutoff }))
  }
}
