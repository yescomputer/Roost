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
  @ObservationIgnored private var pendingSaves = 0
  @ObservationIgnored private var queue: Task<Void, Never>?
  @ObservationIgnored private var listTokens: [String: UInt64] = [:]
  @ObservationIgnored private var nextListToken: UInt64 = 0
  @ObservationIgnored private var hardLaborToken: UInt64 = 0
  @ObservationIgnored private var hardLaborBackgroundTask: Task<Void, Never>?
  @ObservationIgnored private var reservedOrdinals: [String: Int] = [:]

  deinit {
    hardLaborBackgroundTask?.cancel()
  }

  /// Excludes retries, queued edits and remote list refreshes.
  package var hasPendingInitialLoad: Bool {
    !isInvalidated && !filters.settled && generation == 1 && state == .loading
  }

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
    pendingSaves = 0
    saving = false
    listActivity = [:]
    listStatus = [:]
    hardLaborActivity = nil
    hardLaborStatus = nil
    reservedOrdinals = [:]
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
    pendingSaves = 0
    saving = false
    listActivity = [:]
    listStatus = [:]
    hardLaborActivity = nil
    hardLaborStatus = nil
    reservedOrdinals = [:]
    filters = TimelineFilters(
      account: owner?.id, revision: generation << 32, rules: .empty, settled: owner == nil)
    guard let account = owner else {
      state = .idle
      return
    }
    state = .loading
    let expected = generation
    let store = self.store
    let previous = queue
    queue = FilterRulesBackground.startLoad(
      after: previous, store: store, owner: account
    ) { [weak self] prepared in
      if let prepared {
        self?.loaded(prepared, generation: expected)
      } else {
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

  private func loaded(_ prepared: PreparedFilterLoad, generation expected: UInt64) {
    guard !isInvalidated, generation == expected else { return }
    let stored = prepared.stored
    local = stored.local
    bundles = stored.bundles
    keywordLists = stored.keywords
    hardLabor = stored.hardLabor
    unreadableSources = stored.unreadableSources
    state = .ready
    switch prepared.compiled {
    case .success(let set):
      publish(
        set, feedKeywords: prepared.feedKeywords, replyKeywords: prepared.replyKeywords,
        hardLabor: prepared.hardLabor)
    case .failure(let failure):
      storedRejections = failure.reports
      publish(
        filters.rules, feedKeywords: prepared.feedKeywords, replyKeywords: prepared.replyKeywords,
        hardLabor: prepared.hardLabor)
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

  private func applyCompiled(_ compiled: Result<FilterRuleSet, FilterActivationFailure>) {
    switch compiled {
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
    guard !isInvalidated, self.owner == owner, state == .ready else { return .discarded }
    guard !unreadableSources.contains(scope.sourceID) else { return .unreadable }
    let expected = generation
    let store = self.store
    beginSave()
    return await withCheckedContinuation { continuation in
      enqueue { [weak self] in
        guard let self, !self.isInvalidated, self.generation == expected, self.owner == owner else {
          continuation.resume(returning: .discarded)
          return
        }
        guard !self.unreadableSources.contains(scope.sourceID) else {
          self.endSave(generation: expected)
          continuation.resume(returning: .unreadable)
          return
        }
        let result = await FilterRulesBackground.prepareAndSaveKeywords(
          text, scope: scope, owner: owner, store: store)
        guard !self.isInvalidated, self.generation == expected, self.owner == owner else {
          continuation.resume(returning: .discarded)
          return
        }
        switch result {
        case .invalid(let error):
          self.endSave(generation: expected)
          continuation.resume(returning: .invalid(error))
        case .failed:
          self.saveFinished(failed: true, generation: expected)
          continuation.resume(returning: .failed)
        case .saved(let list, let matcher):
          self.keywordLists[scope] = list
          self.publish(
            self.filters.rules, feedKeywords: scope == .feed ? matcher : nil,
            replyKeywords: scope == .replies ? matcher : nil)
          self.saveFinished(failed: false, generation: expected)
          continuation.resume(returning: .saved(list))
        }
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
    guard let owner, state == .ready, !saving,
      !unreadableSources.contains(FilterRuleSource.local.id)
    else { return false }
    do {
      _ = try FilterPattern(expression)
    } catch {
      rejection = error
      return false
    }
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
    let expected = generation
    let snapshotBundles = bundles
    let reuseSet = filters.rules
    beginSave()
    let compiled = await FilterRuleSet.compileInBackground(
      next + snapshotBundles.flatMap(\.rules), reusing: reuseSet)
    guard !isInvalidated, generation == expected, self.owner == owner else {
      return .discarded
    }
    let validatedSet: FilterRuleSet
    switch compiled {
    case .success(let set): validatedSet = set
    case .failure(let error):
      endSave(generation: expected)
      rejection = error.reports.first?.reason
      return .rejected
    }
    if let original, !local.contains(original) {
      endSave(generation: expected)
      return .changed
    }
    rejection = nil
    saveFailed = false
    let store = store
    return await withCheckedContinuation { continuation in
      enqueue { [weak self] in
        guard let self, !self.isInvalidated, self.generation == expected, self.owner == owner else {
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
        guard !self.isInvalidated, self.generation == expected, self.owner == owner else {
          continuation.resume(returning: .discarded)
          return
        }
        let precompiled: FilterRuleSet? = self.bundles == snapshotBundles ? validatedSet : nil
        await self.applySavedLocal(
          next, precompiled: precompiled, reusing: validatedSet, generation: expected)
        continuation.resume(returning: .saved)
      }
    }
  }

  @discardableResult
  private func change(_ next: [FilterRule], owner: AccountRef) -> Bool {
    guard !saving else { return false }
    rejection = nil
    saveFailed = false
    beginSave()
    let expected = generation
    let store = self.store
    enqueue { [weak self] in
      do {
        try await store.saveLocal(next, owner: owner)
        await self?.applySavedLocal(next, precompiled: nil, generation: expected)
      } catch {
        self?.saveFinished(failed: true, generation: expected)
      }
    }
    return true
  }

  /// Adopts a precompiled rule set when active bundles did not change during the save, or compiles
  /// in the background with the current bundles while serialized on `queue`.
  private func applySavedLocal(
    _ rules: [FilterRule], precompiled: FilterRuleSet?, reusing reuse: FilterRuleSet? = nil,
    generation expected: UInt64
  ) async {
    guard !isInvalidated, generation == expected else { return }
    if let precompiled {
      local = rules
      storedRejections = []
      publish(precompiled)
      saveFinished(failed: false, generation: expected)
      return
    }
    let compiled = await FilterRuleSet.compileInBackground(
      rules + bundles.flatMap(\.rules), reusing: reuse ?? filters.rules)
    guard !isInvalidated, generation == expected else { return }
    local = rules
    applyCompiled(compiled)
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
    beginSave()
    let expected = generation
    let store = self.store
    enqueue { [weak self] in
      do {
        try await store.removeBundle(id, owner: owner)
        await self?.removed(id, generation: expected)
      } catch {
        self?.saveFinished(failed: true, generation: expected)
      }
    }
  }

  private func removed(_ id: String, generation expected: UInt64) async {
    guard !isInvalidated, generation == expected else { return }
    let nextBundles = bundles.filter { $0.manifest.source.id != id }
    let compiled = await FilterRuleSet.compileInBackground(
      local + nextBundles.flatMap(\.rules), reusing: filters.rules)
    guard !isInvalidated, generation == expected else { return }
    bundles = nextBundles
    applyCompiled(compiled)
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
    let snapshotLocal = local
    let snapshotOthers = bundles.filter { $0.manifest.source.id != id }
    let others = snapshotOthers.flatMap(\.rules)
    let candidate: FilterRuleSet
    switch await FilterRuleSet.compileInBackground(
      snapshotLocal + others + bundle.rules, reusing: filters.rules)
    {
    case .success(let set): candidate = set
    case .failure(let failure):
      return live() ? .failed(.verification(.rejectedRules(failure.reports))) : .discarded
    }
    guard live() else { return .discarded }
    let store = self.store
    let outcome: RuleListOutcome = await withCheckedContinuation { continuation in
      enqueue { [weak self] in
        do {
          try await store.saveBundle(bundle, owner: owner)
        } catch {
          if let self, !self.isInvalidated, self.generation == expected,
            self.listTokens[id] == token
          {
            self.saveFailed = true
          }
          continuation.resume(returning: .saveFailed)
          return
        }
        // A removal or a newer check queued behind this save decides what stays.
        guard let self, !self.isInvalidated, self.generation == expected,
          self.listTokens[id] == token
        else {
          continuation.resume(returning: .discarded)
          return
        }
        self.saveFailed = false
        let unchangedInputs =
          self.local == snapshotLocal
          && self.bundles.filter { $0.manifest.source.id != id } == snapshotOthers
        var nextBundles = self.bundles
        if let index = nextBundles.firstIndex(where: { $0.manifest.source.id == id }) {
          nextBundles[index] = bundle
        } else {
          nextBundles.append(bundle)
          nextBundles.sort {
            $0.manifest.source.id.utf8.lexicographicallyPrecedes($1.manifest.source.id.utf8)
          }
        }
        if unchangedInputs {
          self.bundles = nextBundles
          self.storedRejections = []
          self.publish(candidate)
        } else {
          let compiled = await FilterRuleSet.compileInBackground(
            self.local + nextBundles.flatMap(\.rules), reusing: candidate)
          guard !self.isInvalidated, self.generation == expected, self.listTokens[id] == token
          else {
            continuation.resume(returning: .discarded)
            return
          }
          self.bundles = nextBundles
          self.applyCompiled(compiled)
        }
        continuation.resume(returning: current == nil ? .added : .updated)
      }
    }
    return outcome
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
    let next = hardLabor.withEnabled(enabled)
    saveFailed = false
    if let outcome = await persistHardLabor(
      next, owner: owner, expected: expected, token: token, requireEnabled: false,
      reportFailure: true, successOutcome: enabled ? nil : .disabled, recordStatus: nil)
    {
      return outcome
    }
    guard live() else { return .discarded }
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
    let updated = HardLaborFilterList(enabled: true, snapshot: snapshot)
    let outcome = HardLaborOutcome.updated(count: updated.handles.count)
    return await persistHardLabor(
      updated, owner: owner, expected: expected, token: token, requireEnabled: true,
      reportFailure: reportFailure, successOutcome: outcome,
      recordStatus: reportFailure ? outcome : nil) ?? outcome
  }

  private func persistHardLabor(
    _ next: HardLaborFilterList, owner: AccountRef, expected: UInt64, token: UInt64,
    requireEnabled: Bool, reportFailure: Bool, successOutcome: HardLaborOutcome?,
    recordStatus: HardLaborOutcome?
  ) async -> HardLaborOutcome? {
    let store = self.store
    return await withCheckedContinuation { continuation in
      enqueue { [weak self] in
        @MainActor func isLive(_ model: FilterRulesModel) -> Bool {
          !model.isInvalidated && model.generation == expected && model.owner == owner
            && model.hardLaborToken == token && (!requireEnabled || model.hardLabor.enabled)
        }
        guard let self, isLive(self) else {
          continuation.resume(returning: .discarded)
          return
        }
        let matcher = await FilterRulesBackground.saveHardLaborAndMakeMatcher(
          next, owner: owner, store: store)
        guard isLive(self) else {
          continuation.resume(returning: .discarded)
          return
        }
        guard let matcher else {
          self.saveFailed = true
          if reportFailure { self.hardLaborStatus = .saveFailed }
          continuation.resume(returning: .saveFailed)
          return
        }
        self.saveFailed = false
        self.hardLabor = next
        self.publish(self.filters.rules, hardLabor: matcher)
        if let recordStatus { self.hardLaborStatus = recordStatus }
        continuation.resume(returning: successOutcome)
      }
    }
  }

  private func beginSave() {
    pendingSaves += 1
    saving = true
  }

  private func endSave(generation expected: UInt64) {
    guard generation == expected else { return }
    pendingSaves = max(0, pendingSaves - 1)
    saving = pendingSaves > 0
  }

  private func saveFinished(failed: Bool, generation expected: UInt64) {
    guard generation == expected else { return }
    endSave(generation: expected)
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

private nonisolated struct PreparedFilterLoad: Sendable {
  let stored: StoredFilterRules
  let compiled: Result<FilterRuleSet, FilterActivationFailure>
  let feedKeywords: KeywordMatcher
  let replyKeywords: KeywordMatcher
  let hardLabor: HardLaborHandleMatcher
}

private nonisolated enum KeywordSaveResult: Sendable {
  case saved(KeywordFilterList, KeywordMatcher)
  case invalid(KeywordFilterValidationError)
  case failed
}

private nonisolated enum FilterRulesBackground {
  static func startLoad(
    after previous: Task<Void, Never>?,
    store: any FilterRuleStoring,
    owner: AccountRef,
    deliver: @escaping @MainActor @Sendable (PreparedFilterLoad?) -> Void
  ) -> Task<Void, Never> {
    Task {
      await previous?.value
      let prepared = await loadAndPrepare(store: store, owner: owner)
      await deliver(prepared)
    }
  }

  @concurrent
  static func loadAndPrepare(
    store: any FilterRuleStoring, owner: AccountRef
  ) async -> PreparedFilterLoad? {
    do {
      let stored = try await store.read(owner: owner)
      let compiled = FilterRuleSet.compile(stored.local + stored.bundles.flatMap(\.rules))
      let feedKeywords = (stored.keywords[.feed] ?? .empty).makeMatcher()
      let replyKeywords = (stored.keywords[.replies] ?? .empty).makeMatcher()
      let hardLabor = stored.hardLabor.makeMatcher()
      return PreparedFilterLoad(
        stored: stored, compiled: compiled, feedKeywords: feedKeywords,
        replyKeywords: replyKeywords, hardLabor: hardLabor)
    } catch {
      return nil
    }
  }

  @concurrent
  static func prepareAndSaveKeywords(
    _ text: String, scope: KeywordFilterScope, owner: AccountRef, store: any FilterRuleStoring
  ) async -> KeywordSaveResult {
    let list: KeywordFilterList
    do { list = try KeywordFilterList(text: text) } catch { return .invalid(error) }
    do {
      try await store.saveKeywords(list, scope: scope, owner: owner)
    } catch {
      return .failed
    }
    return .saved(list, list.makeMatcher())
  }

  @concurrent
  static func saveHardLaborAndMakeMatcher(
    _ list: HardLaborFilterList, owner: AccountRef, store: any FilterRuleStoring
  ) async -> HardLaborHandleMatcher? {
    do {
      try await store.saveHardLabor(list, owner: owner)
    } catch {
      return nil
    }
    return list.makeMatcher()
  }
}
