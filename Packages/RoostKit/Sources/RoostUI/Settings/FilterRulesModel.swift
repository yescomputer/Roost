public import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

/// The active account's filter rules for its pages, with the revision that tells pages to
/// project again.
public struct TimelineFilters: Sendable, Equatable {
  public let account: AccountID?
  public let revision: UInt64
  public let rules: FilterRuleSet
  public let feedKeywords: KeywordMatcher
  public let replyKeywords: KeywordMatcher
  public let hardLabor: HardLaborHandleMatcher
  /// False while the account's rules are still being read; pages wait, so muted posts never
  /// flash on screen. A failed read settles with no rules and is reported in settings.
  public let settled: Bool
  public init(
    account: AccountID?, revision: UInt64, rules: FilterRuleSet, settled: Bool,
    feedKeywords: KeywordMatcher = .empty, replyKeywords: KeywordMatcher = .empty,
    hardLabor: HardLaborHandleMatcher = .empty
  ) {
    self.account = account
    self.revision = revision
    self.rules = rules
    self.settled = settled
    self.feedKeywords = feedKeywords
    self.replyKeywords = replyKeywords
    self.hardLabor = hardLabor
  }
  public static let none = TimelineFilters(account: nil, revision: 0, rules: .empty, settled: true)
  public static func == (lhs: TimelineFilters, rhs: TimelineFilters) -> Bool {
    lhs.account == rhs.account && lhs.revision == rhs.revision && lhs.settled == rhs.settled
  }
}

/// Loads, edits and activates one account's filter rules. A new rule is compiled together with
/// every active rule before anything is saved, so a rejected rule never replaces the working set
/// and its reason is shown (TEXT-11). Rule lists from GitHub are pinned to a commit and verified
/// before they are saved; a failed check keeps the previous version (SETTINGS-06). Saves run one
/// at a time; a late result for another account or session, or for a list that was removed or
/// checked again since, is dropped.
@MainActor @Observable
public final class FilterRulesModel {
  public enum LoadState: Sendable, Equatable { case idle, loading, ready, failed }
  public enum RuleListActivity: Sendable, Equatable { case adding, updating }
  public enum HardLaborActivity: Sendable, Equatable { case updating }
  public enum RuleSaveOutcome: Sendable, Equatable {
    case saved, rejected, failed, changed, discarded
  }
  public enum KeywordSaveOutcome: Sendable, Equatable {
    case saved(KeywordFilterList)
    case invalid(KeywordFilterValidationError)
    case failed, unreadable, discarded
  }
  public enum HardLaborOutcome: Sendable, Equatable {
    case enabled
    case disabled
    case updated(count: Int)
    case failed(HardLaborFetchFailure)
    case unreadable
    case discarded
    case saveFailed
  }
  public enum RuleListOutcome: Sendable, Equatable {
    case added, updated
    /// The ref still points to the commit in use; nothing was downloaded.
    case upToDate
    case failed(RuleListFailure)
    /// The file is already one of the account's rule lists.
    case duplicate
    /// The account changed, the list was removed, or a newer check replaced this one.
    case discarded
    case saveFailed
  }
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var state: LoadState = .idle
  public private(set) var local: [FilterRule] = []
  public private(set) var bundles: [VerifiedFilterBundle] = []
  public private(set) var keywordLists: [KeywordFilterScope: KeywordFilterList] = [:]
  public private(set) var hardLabor: HardLaborFilterList = .disabled
  public private(set) var unreadableSources: [String] = []
  public private(set) var filters = TimelineFilters.none
  /// Why the last proposed rule was refused; cleared by the next successful change.
  public private(set) var rejection: FilterRuleRejection?
  /// Stored rules that no longer compile; the previous set, if any, stays active.
  public private(set) var storedRejections: [FilterRuleRejectionReport] = []
  public private(set) var saving = false
  public private(set) var saveFailed = false
  /// Rule lists being added or checked, by source.
  public private(set) var listActivity: [String: RuleListActivity] = [:]
  /// The last check of each rule list in use.
  public private(set) var listStatus: [String: RuleListOutcome] = [:]
  public private(set) var hardLaborActivity: HardLaborActivity?
  public private(set) var hardLaborStatus: HardLaborOutcome?
  @ObservationIgnored private let store: any FilterRuleStoring
  @ObservationIgnored private let lists: (any FilterRuleListFetching)?
  @ObservationIgnored private let hardLaborSource: (any HardLaborListFetching)?
  @ObservationIgnored private let now: @Sendable () -> Date
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var queue: Task<Void, Never>?
  @ObservationIgnored private var listTokens: [String: UInt64] = [:]
  @ObservationIgnored private var nextListToken: UInt64 = 0
  @ObservationIgnored private var hardLaborToken: UInt64 = 0
  @ObservationIgnored private var hardLaborBackgroundTask: Task<Void, Never>?
  @ObservationIgnored private var reservedOrdinals: [String: Int] = [:]
  /// The set compiled to validate the latest change; its patterns are reused when the change is
  /// applied, so a save compiles each new pattern once.
  @ObservationIgnored private var validated: FilterRuleSet?

  /// Without `lists`, rule lists already saved still apply but none can be added or updated.
  public init(
    store: any FilterRuleStoring, lists: (any FilterRuleListFetching)? = nil,
    hardLabor: (any HardLaborListFetching)? = nil,
    owner: AccountRef? = nil,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.store = store
    self.lists = lists
    self.hardLaborSource = hardLabor
    self.owner = owner
    self.now = now
    if owner != nil {
      startLoad()
    }
  }

  public var canFetchRuleLists: Bool { lists != nil }
  public var canFetchHardLabor: Bool { hardLaborSource != nil }

  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation += 1
    hardLaborToken += 1
    hardLaborBackgroundTask?.cancel()
    hardLaborBackgroundTask = nil
    local = []
    bundles = []
    keywordLists = [:]
    hardLabor = .disabled
    unreadableSources = []
    rejection = nil
    storedRejections = []
    saveFailed = false
    saving = false
    listActivity = [:]
    listStatus = [:]
    hardLaborActivity = nil
    hardLaborStatus = nil
    reservedOrdinals = [:]
    validated = nil
    filters = TimelineFilters(
      account: nil, revision: generation << 32, rules: .empty, settled: true)
    state = .idle
  }

  public func retry() {
    guard !isInvalidated else { return }
    startLoad()
  }

  private func startLoad() {
    generation += 1
    hardLaborToken += 1
    hardLaborBackgroundTask?.cancel()
    hardLaborBackgroundTask = nil
    local = []
    bundles = []
    keywordLists = [:]
    hardLabor = .disabled
    unreadableSources = []
    rejection = nil
    storedRejections = []
    saveFailed = false
    saving = false
    listActivity = [:]
    listStatus = [:]
    hardLaborActivity = nil
    hardLaborStatus = nil
    reservedOrdinals = [:]
    validated = nil
    filters = TimelineFilters(
      account: owner?.id, revision: generation << 32, rules: .empty, settled: owner == nil)
    guard let account = owner else {
      state = .idle
      return
    }
    state = .loading
    let expected = generation
    let store = self.store
    enqueue { [weak self] in
      do {
        let stored = try await store.read(owner: account)
        let compiled = await FilterRuleSet.compileInBackground(
          stored.local + stored.bundles.flatMap(\.rules))
        self?.loaded(stored, compiled: compiled, generation: expected)
      } catch {
        self?.failedLoading(generation: expected)
      }
    }
  }

  private func failedLoading(generation expected: UInt64) {
    guard !isInvalidated, generation == expected else { return }
    state = .failed
    filters = TimelineFilters(
      account: owner?.id, revision: filters.revision + 1, rules: filters.rules, settled: true,
      feedKeywords: filters.feedKeywords, replyKeywords: filters.replyKeywords,
      hardLabor: filters.hardLabor)
  }

  private func loaded(
    _ stored: StoredFilterRules, compiled: Result<FilterRuleSet, FilterActivationFailure>,
    generation expected: UInt64
  ) {
    guard !isInvalidated, generation == expected else { return }
    local = stored.local
    bundles = stored.bundles
    keywordLists = stored.keywords
    hardLabor = stored.hardLabor
    unreadableSources = stored.unreadableSources
    state = .ready
    let feed = (keywordLists[.feed] ?? .empty).makeMatcher()
    let replies = (keywordLists[.replies] ?? .empty).makeMatcher()
    let hardLaborMatcher = stored.hardLabor.makeMatcher()
    switch compiled {
    case .success(let set):
      publish(set, feedKeywords: feed, replyKeywords: replies, hardLabor: hardLaborMatcher)
    case .failure(let failure):
      storedRejections = failure.reports
      publish(
        filters.rules, feedKeywords: feed, replyKeywords: replies, hardLabor: hardLaborMatcher)
    }
    if let owner, hardLaborSource != nil,
      !unreadableSources.contains(HardLaborFilterList.sourceID),
      stored.hardLabor.needsRefresh(now: now())
    {
      hardLaborToken += 1
      let token = hardLaborToken
      hardLaborBackgroundTask = Task { @MainActor [weak self] in
        _ = await self?.fetchAndSaveHardLabor(
          owner: owner, expected: expected, token: token, reportFailure: false)
      }
    }
  }

  /// Compiles the rules now in use; a set that no longer compiles keeps the previous one active.
  private func compileRules() {
    let reusable = validated ?? filters.rules
    validated = nil
    switch FilterRuleSet.compile(local + bundles.flatMap(\.rules), reusing: reusable) {
    case .success(let set):
      storedRejections = []
      publish(set)
    case .failure(let failure):
      storedRejections = failure.reports
    }
  }

  private func publish(
    _ set: FilterRuleSet, feedKeywords: KeywordMatcher? = nil,
    replyKeywords: KeywordMatcher? = nil, hardLabor: HardLaborHandleMatcher? = nil
  ) {
    filters = TimelineFilters(
      account: owner?.id, revision: filters.revision + 1, rules: set, settled: true,
      feedKeywords: feedKeywords ?? filters.feedKeywords,
      replyKeywords: replyKeywords ?? filters.replyKeywords,
      hardLabor: hardLabor ?? filters.hardLabor)
  }

  /// The editor keeps its draft until this returns .saved. Its captured AccountRef must
  /// still own the model both before the queued write starts and after the store returns.
  public func saveKeywords(
    _ text: String, scope: KeywordFilterScope, owner: AccountRef
  ) async -> KeywordSaveOutcome {
    guard self.owner == owner, state == .ready else { return .discarded }
    guard !unreadableSources.contains(scope.sourceID) else { return .unreadable }
    let list: KeywordFilterList
    do { list = try KeywordFilterList(text: text) } catch { return .invalid(error) }
    let matcher = list.makeMatcher()
    let expected = generation
    let store = self.store
    saveFailed = false
    saving = true
    return await withCheckedContinuation { continuation in
      enqueue { [weak self] in
        guard let self, self.generation == expected, self.owner == owner else {
          continuation.resume(returning: .discarded)
          return
        }
        do { try await store.saveKeywords(list, scope: scope, owner: owner) } catch {
          guard self.generation == expected else {
            continuation.resume(returning: .discarded)
            return
          }
          self.saveFinished(failed: true, generation: expected)
          continuation.resume(returning: .failed)
          return
        }
        guard self.generation == expected else {
          continuation.resume(returning: .discarded)
          return
        }
        self.keywordLists[scope] = list
        self.publish(
          self.filters.rules, feedKeywords: scope == .feed ? matcher : nil,
          replyKeywords: scope == .replies ? matcher : nil)
        self.saveFinished(failed: false, generation: expected)
        continuation.resume(returning: .saved(list))
      }
    }
  }

  /// A refusal describes the rule as it was entered; editing it drops the reason.
  public func clearRejection() { rejection = nil }

  /// Returns false when the rule is refused; its reason is in `rejection`.
  @discardableResult
  public func add(
    _ expression: FilterExpression, action: FilterAction = .hide, fields: FilterFields = .text
  ) -> Bool {
    guard let owner, state == .ready, !unreadableSources.contains(FilterRuleSource.local.id)
    else { return false }
    let rule = FilterRule(
      id: UUID().uuidString, order: (local.map(\.order).max() ?? -1) + 1,
      expression: expression, fields: fields, action: action)
    return change(local + [rule], owner: owner)
  }

  public func remove(_ id: String) {
    remove([id])
  }
  public func remove(_ ids: Set<String>) {
    guard let owner, state == .ready else { return }
    change(local.filter { !ids.contains($0.id) }, owner: owner)
  }

  /// An edit preserves identity and priority and closes only after its local write succeeds.
  public func saveRule(
    _ expression: FilterExpression, action: FilterAction, fields: FilterFields,
    replacing original: FilterRule?, owner: AccountRef
  ) async -> RuleSaveOutcome {
    guard self.owner == owner, state == .ready, !saving,
      !unreadableSources.contains(FilterRuleSource.local.id)
    else { return .discarded }
    if let original, !local.contains(original) { return .changed }
    let rule = FilterRule(
      id: original?.id ?? UUID().uuidString, source: original?.source ?? .local,
      order: original?.order ?? (local.map(\.order).max() ?? -1) + 1,
      priority: original?.priority ?? 0, expression: expression, fields: fields, action: action)
    let next = original == nil ? local + [rule] : local.map { $0.id == rule.id ? rule : $0 }
    switch FilterRuleSet.compile(next + bundles.flatMap(\.rules), reusing: filters.rules) {
    case .success(let set): validated = set
    case .failure(let error):
      rejection = error.reports.first?.reason
      return .rejected
    }
    rejection = nil
    saveFailed = false
    saving = true
    let expected = generation
    let store = store
    return await withCheckedContinuation { continuation in
      enqueue { [weak self] in
        guard let self, self.generation == expected, self.owner == owner else {
          continuation.resume(returning: .discarded)
          return
        }
        do { try await store.saveLocal(next, owner: owner) } catch {
          guard self.generation == expected else {
            continuation.resume(returning: .discarded)
            return
          }
          self.saveFinished(failed: true, generation: expected)
          continuation.resume(returning: .failed)
          return
        }
        guard self.generation == expected, self.owner == owner else {
          continuation.resume(returning: .discarded)
          return
        }
        self.saved(next, generation: expected)
        continuation.resume(returning: .saved)
      }
    }
  }

  @discardableResult
  private func change(_ next: [FilterRule], owner: AccountRef) -> Bool {
    guard !saving else { return false }
    switch FilterRuleSet.compile(next + bundles.flatMap(\.rules), reusing: filters.rules) {
    case .success(let set): validated = set
    case .failure(let failure):
      rejection = failure.reports.first?.reason
      return false
    }
    rejection = nil
    saveFailed = false
    saving = true
    let expected = generation
    let store = self.store
    enqueue { [weak self] in
      do {
        try await store.saveLocal(next, owner: owner)
        self?.saved(next, generation: expected)
      } catch {
        self?.saveFinished(failed: true, generation: expected)
      }
    }
    return true
  }

  /// Compiles again with the lists in use now, which may have changed while this save waited.
  private func saved(_ rules: [FilterRule], generation expected: UInt64) {
    guard generation == expected else { return }
    local = rules
    compileRules()
    saveFinished(failed: false, generation: expected)
  }

  /// Pins the file, verifies it and saves it as a new rule list after every existing one.
  public func addRuleList(_ file: GitHubRuleFile) async -> RuleListOutcome {
    guard let owner, state == .ready, lists != nil else { return .discarded }
    let id = file.sourceID
    guard !bundles.contains(where: { $0.manifest.source.id == id }),
      !unreadableSources.contains(id), listActivity[id] == nil
    else { return .duplicate }
    let ordinal =
      max(
        bundles.map(\.manifest.source.ordinal).max() ?? 0, reservedOrdinals.values.max() ?? 0)
      + 1
    reservedOrdinals[id] = ordinal
    defer { reservedOrdinals[id] = nil }
    return await check(
      file, source: FilterRuleSource(id: id, ordinal: ordinal), current: nil, owner: owner)
  }

  /// Resolves the list's ref again; a new commit is verified before it replaces the old one.
  @discardableResult
  public func updateRuleList(_ id: String) async -> RuleListOutcome {
    guard let owner, state == .ready, lists != nil,
      let bundle = bundles.first(where: { $0.manifest.source.id == id }),
      let file = bundle.manifest.github
    else { return .discarded }
    let outcome = await check(file, source: bundle.manifest.source, current: bundle, owner: owner)
    if outcome != .discarded, bundles.contains(where: { $0.manifest.source.id == id }) {
      listStatus[id] = outcome
    }
    return outcome
  }

  public func removeRuleList(_ id: String) {
    guard let owner, state == .ready, bundles.contains(where: { $0.manifest.source.id == id })
    else { return }
    // Any check still running for this list is dropped.
    nextListToken += 1
    listTokens[id] = nextListToken
    listActivity[id] = nil
    listStatus[id] = nil
    saveFailed = false
    saving = true
    let expected = generation
    let store = self.store
    enqueue { [weak self] in
      do {
        try await store.removeBundle(id, owner: owner)
        self?.removed(id, generation: expected)
      } catch {
        self?.saveFinished(failed: true, generation: expected)
      }
    }
  }

  private func removed(_ id: String, generation expected: UInt64) {
    guard generation == expected else { return }
    bundles.removeAll { $0.manifest.source.id == id }
    compileRules()
    saveFinished(failed: false, generation: expected)
  }

  private func check(
    _ file: GitHubRuleFile, source: FilterRuleSource, current: VerifiedFilterBundle?,
    owner: AccountRef
  ) async -> RuleListOutcome {
    guard let lists else { return .discarded }
    let id = source.id
    nextListToken += 1
    let token = nextListToken
    let expected = generation
    listTokens[id] = token
    listActivity[id] = current == nil ? .adding : .updating
    func live() -> Bool { generation == expected && listTokens[id] == token }
    defer { if live() { listActivity[id] = nil } }

    let manifest: FilterRuleBundleManifest
    switch await lists.pin(file, source: source) {
    case .success(let pinned): manifest = pinned
    case .failure(let failure): return live() ? .failed(.lookup(failure)) : .discarded
    }
    guard live() else { return .discarded }
    if let current, current.manifest == manifest { return .upToDate }
    let bundle: VerifiedFilterBundle
    switch await lists.verify(manifest, now: Date()) {
    case .success(let verified): bundle = verified
    case .failure(let failure): return live() ? .failed(.verification(failure)) : .discarded
    }
    guard live() else { return .discarded }
    let others = bundles.filter { $0.manifest.source.id != id }.flatMap(\.rules)
    let candidate: FilterRuleSet
    switch await FilterRuleSet.compileInBackground(
      local + others + bundle.rules, reusing: filters.rules)
    {
    case .success(let set): candidate = set
    case .failure(let failure):
      return live() ? .failed(.verification(.rejectedRules(failure.reports))) : .discarded
    }
    guard live() else { return .discarded }
    let store = self.store
    let saved: Bool = await withCheckedContinuation { continuation in
      enqueue {
        do {
          try await store.saveBundle(bundle, owner: owner)
          continuation.resume(returning: true)
        } catch {
          continuation.resume(returning: false)
        }
      }
    }
    // A removal or a newer check queued behind this save decides what stays.
    guard live() else { return .discarded }
    guard saved else {
      saveFailed = true
      return .saveFailed
    }
    saveFailed = false
    if let index = bundles.firstIndex(where: { $0.manifest.source.id == id }) {
      bundles[index] = bundle
    } else {
      bundles.append(bundle)
      bundles.sort {
        $0.manifest.source.id.utf8.lexicographicallyPrecedes($1.manifest.source.id.utf8)
      }
    }
    validated = candidate
    compileRules()
    return current == nil ? .added : .updated
  }

  /// Toggles hard-labor account collapsing. Cached handles are preserved when turned off so
  /// turning it back on works offline and triggers a refresh of the public list.
  @discardableResult
  public func setHardLaborEnabled(_ enabled: Bool, owner: AccountRef) async -> HardLaborOutcome {
    guard !isInvalidated, self.owner == owner, state == .ready else { return .discarded }
    guard !unreadableSources.contains(HardLaborFilterList.sourceID) else { return .unreadable }
    hardLaborBackgroundTask?.cancel()
    hardLaborBackgroundTask = nil
    hardLaborToken += 1
    let token = hardLaborToken
    let expected = generation
    func live() -> Bool {
      !isInvalidated && generation == expected && self.owner == owner && hardLaborToken == token
    }
    hardLaborStatus = nil
    if !enabled { hardLaborActivity = nil }
    let next = HardLaborFilterList(
      enabled: enabled, handles: hardLabor.handles, updatedAt: hardLabor.updatedAt)
    let store = self.store
    saveFailed = false
    let saved: Bool = await withCheckedContinuation { continuation in
      enqueue {
        do {
          try await store.saveHardLabor(next, owner: owner)
          continuation.resume(returning: true)
        } catch {
          continuation.resume(returning: false)
        }
      }
    }
    guard live() else { return .discarded }
    guard saved else {
      saveFailed = true
      hardLaborStatus = .saveFailed
      return .saveFailed
    }
    saveFailed = false
    hardLabor = next
    publish(filters.rules, hardLabor: next.makeMatcher())
    guard enabled else { return .disabled }
    guard hardLaborSource != nil else { return .enabled }
    return await fetchAndSaveHardLabor(
      owner: owner, expected: expected, token: token, reportFailure: true)
  }

  /// Refreshes the public hardlabor.ai listed handles; on failure, the cached copy stays active.
  @discardableResult
  public func updateHardLabor() async -> HardLaborOutcome {
    guard !isInvalidated, let owner, state == .ready, hardLabor.enabled, hardLaborSource != nil
    else { return .discarded }
    guard !unreadableSources.contains(HardLaborFilterList.sourceID) else { return .unreadable }
    hardLaborBackgroundTask?.cancel()
    hardLaborBackgroundTask = nil
    hardLaborToken += 1
    let token = hardLaborToken
    let expected = generation
    return await fetchAndSaveHardLabor(
      owner: owner, expected: expected, token: token, reportFailure: true)
  }

  private func fetchAndSaveHardLabor(
    owner: AccountRef, expected: UInt64, token: UInt64, reportFailure: Bool
  ) async -> HardLaborOutcome {
    guard let hardLaborSource else { return .discarded }
    func live() -> Bool {
      !isInvalidated && generation == expected && self.owner == owner && hardLaborToken == token
        && hardLabor.enabled
    }
    guard live() else { return .discarded }
    hardLaborActivity = .updating
    defer { if live() { hardLaborActivity = nil } }

    let snapshot: HardLaborListedSnapshot
    switch await hardLaborSource.fetchListed(now: now()) {
    case .success(let value): snapshot = value
    case .failure(let failure):
      guard live() else { return .discarded }
      if reportFailure { hardLaborStatus = .failed(failure) }
      return .failed(failure)
    }
    guard live() else { return .discarded }
    let updated = HardLaborFilterList(
      enabled: true, handles: snapshot.handles, updatedAt: snapshot.fetchedAt)
    let store = self.store
    let saved: Bool = await withCheckedContinuation { continuation in
      enqueue {
        do {
          try await store.saveHardLabor(updated, owner: owner)
          continuation.resume(returning: true)
        } catch {
          continuation.resume(returning: false)
        }
      }
    }
    guard live() else { return .discarded }
    guard saved else {
      saveFailed = true
      if reportFailure { hardLaborStatus = .saveFailed }
      return .saveFailed
    }
    saveFailed = false
    hardLabor = updated
    publish(filters.rules, hardLabor: updated.makeMatcher())
    let outcome = HardLaborOutcome.updated(count: updated.handles.count)
    if reportFailure { hardLaborStatus = outcome }
    return outcome
  }

  private func saveFinished(failed: Bool, generation expected: UInt64) {
    guard generation == expected else { return }
    saving = false
    saveFailed = failed
  }

  /// Reads and writes run in order, so an older save can never land after a newer one.
  private func enqueue(_ work: @escaping @MainActor () async -> Void) {
    let previous = queue
    queue = Task { @MainActor in
      await previous?.value
      await work()
    }
  }
}
