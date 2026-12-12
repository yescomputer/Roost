import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostPlatform
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostComposition
@testable import RoostUI

struct InitialAccountSettingsTests {
  private enum InitialCoalesceTestError: Error { case forced }

  private actor ControlledInitialPreferenceStore: PreferenceStoring {
    private let base: PreferenceStore
    private var gates: [AccountID: TestSuspension]
    private var failing: Set<AccountID>
    nonisolated let entered = TestEvents<AccountRef>()

    init(
      base: PreferenceStore, gates: [AccountID: TestSuspension] = [:],
      failing: Set<AccountID> = []
    ) {
      self.base = base
      self.gates = gates
      self.failing = failing
    }

    func setGate(_ gate: TestSuspension?, for account: AccountID) {
      gates[account] = gate
    }

    func setFailing(_ shouldFail: Bool, for account: AccountID) {
      if shouldFail { failing.insert(account) } else { failing.remove(account) }
    }

    func synchronize(_ owner: AccountRef) async {
      await base.synchronize(owner)
    }

    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      if let owner {
        entered.send(owner)
        if let gate = gates[owner.id] {
          try await gate.wait()
        }
        if failing.contains(owner.id) {
          throw InitialCoalesceTestError.forced
        }
      }
      return try await base.read(scope, owner: owner)
    }

    func write(
      _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      try await base.write(value, key: key, scope: scope, owner: owner)
    }

    func apply(
      _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      try await base.apply(values, expected: expected, owner: owner)
    }
  }

  private actor ControlledInitialFilterStore: FilterRuleStoring {
    private let base: FilterRuleStore
    private var gates: [AccountID: TestSuspension]
    private var failing: Set<AccountID>
    private var overrides: [AccountID: StoredFilterRules]
    private var saveGates: [AccountID: TestSuspension]
    nonisolated let entered = TestEvents<AccountRef>()
    nonisolated let saveEntered = TestEvents<AccountRef>()

    init(
      base: FilterRuleStore,
      gates: [AccountID: TestSuspension] = [:],
      failing: Set<AccountID> = [],
      overrides: [AccountID: StoredFilterRules] = [:],
      saveGates: [AccountID: TestSuspension] = [:]
    ) {
      self.base = base
      self.gates = gates
      self.failing = failing
      self.overrides = overrides
      self.saveGates = saveGates
    }

    func setGate(_ gate: TestSuspension?, for account: AccountID) {
      gates[account] = gate
    }

    func setFailing(_ shouldFail: Bool, for account: AccountID) {
      if shouldFail { failing.insert(account) } else { failing.remove(account) }
    }

    func read(owner: AccountRef) async throws -> StoredFilterRules {
      entered.send(owner)
      if let gate = gates[owner.id] {
        try await gate.wait()
      }
      if failing.contains(owner.id) {
        throw InitialCoalesceTestError.forced
      }
      if let stored = overrides[owner.id] {
        return stored
      }
      return try await base.read(owner: owner)
    }

    func saveLocal(_ rules: [FilterRule], owner: AccountRef) async throws {
      saveEntered.send(owner)
      if let gate = saveGates[owner.id] {
        try await gate.wait()
      }
      try await base.saveLocal(rules, owner: owner)
    }

    func saveBundle(_ bundle: VerifiedFilterBundle, owner: AccountRef) async throws {
      try await base.saveBundle(bundle, owner: owner)
    }

    func removeBundle(_ source: String, owner: AccountRef) async throws {
      try await base.removeBundle(source, owner: owner)
    }

    func saveKeywords(_ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef)
      async throws
    {
      try await base.saveKeywords(list, scope: scope, owner: owner)
    }

    func saveHardLabor(_ list: HardLaborFilterList, owner: AccountRef) async throws {
      try await base.saveHardLabor(list, owner: owner)
    }
  }

  private actor HeldHardLaborSource: HardLaborListFetching {
    nonisolated let entered = TestEvents<Void>()
    private let gate: TestSuspension

    init(gate: TestSuspension) {
      self.gate = gate
    }

    func fetchListed(now: Date) async -> Result<HardLaborListedSnapshot, HardLaborFetchFailure> {
      entered.send(())
      do {
        try await gate.wait()
      } catch {
        return .failure(.cancelled)
      }
      return .success(HardLaborListedSnapshot(handles: ["example"], fetchedAt: now))
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func waitForInitialActiveAccountReadResolvesImmediatelyOnActiveReads() async throws {
    let activeID = AccountID(userID: "100101")
    let otherID = AccountID(userID: "100102")
    let activePrefGate = TestSuspension()
    let otherPrefGate = TestSuspension()
    let activeFilterGate = TestSuspension()
    let otherFilterGate = TestSuspension()
    let hardLaborGate = TestSuspension()
    let neverFires = TestSuspension()
    defer {
      activePrefGate.release()
      otherPrefGate.release()
      activeFilterGate.release()
      otherFilterGate.release()
      hardLaborGate.release()
      neverFires.release()
    }

    let prefStoreBox = Mutex<ControlledInitialPreferenceStore?>(nil)
    let filterStoreBox = Mutex<ControlledInitialFilterStore?>(nil)
    let hardLabor = HeldHardLaborSource(gate: hardLaborGate)
    let activeRule = FilterRule(
      id: "startup-rule", order: 0, expression: FilterExpression(kind: .keyword, source: "spoiler"))

    let fixture = try await AssemblyFixture.make(
      preferenceStore: { persistence in
        let store = ControlledInitialPreferenceStore(
          base: PreferenceStore(persistence: persistence),
          gates: [activeID: activePrefGate, otherID: otherPrefGate])
        prefStoreBox.withLock { $0 = store }
        return store
      },
      filterStore: { persistence in
        let store = ControlledInitialFilterStore(
          base: FilterRuleStore(persistence: persistence),
          gates: [activeID: activeFilterGate, otherID: otherFilterGate],
          overrides: [
            activeID: StoredFilterRules(
              local: [activeRule], bundles: [], unreadableSources: [], hardLabor: .initial)
          ])
        filterStoreBox.withLock { $0 = store }
        return store
      },
      hardLaborSource: hardLabor)
    defer { fixture.clean() }

    let prefStore = try #require(prefStoreBox.withLock { $0 })
    let filterStore = try #require(filterStoreBox.withLock { $0 })
    let snapshot = try #require(fixture.service.current)
    let active = try #require(snapshot.accounts.first { $0.id == activeID }?.reference)
    let other = try #require(snapshot.accounts.first { $0.id == otherID }?.reference)

    let rawStore = PreferenceStore(persistence: fixture.persistence)
    _ = try await rawStore.write(
      "latest", key: .homeSort, scope: .account(active.id), owner: active)

    fixture.environment.bindInitialSnapshot(snapshot)
    let deadlineEntered = TestEvents<Duration>()
    let waitTask = Task {
      try await fixture.environment.waitForInitialActiveAccountRead { budget in
        deadlineEntered.send(budget)
        try await neverFires.wait()
      }
    }

    _ = try await prefStore.entered.next(where: { $0 == active })
    _ = try await filterStore.entered.next(where: { $0 == active })
    #expect(try await deadlineEntered.next() == ReadingEnvironment.initialActiveAccountReadBudget)

    activePrefGate.release()
    activeFilterGate.release()
    try await waitTask.value

    let rootPreferences = fixture.environment.core.preferences
    let activeScope = try #require(fixture.environment.scope(ifPresentFor: active))
    let otherScope = try #require(fixture.environment.scope(ifPresentFor: other))
    #expect(rootPreferences.accountState == .ready)
    #expect(rootPreferences.homeSort(for: active) == .latest)
    #expect(activeScope.settings.preferences.accountState == .ready)
    #expect(activeScope.settings.preferences.homeSort(for: active) == .latest)
    #expect(activeScope.settings.filters.state == .ready)
    #expect(activeScope.settings.filters.filters.settled)
    #expect(activeScope.settings.filters.local.map(\.id) == ["startup-rule"])
    // Non-active account reads remain untouched and never gate startup readiness.
    #expect(otherScope.settings.preferences.accountState == .loading)
    #expect(!otherScope.settings.filters.filters.settled)
    // Hard-labor network refresh runs asynchronously without gating initial coalescing.
    _ = try await hardLabor.entered.next()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func waitForInitialActiveAccountReadExitsAtBudgetWithoutCancellingSlowActiveReads() async throws {
    let activeID = AccountID(userID: "100101")
    let activePrefGate = TestSuspension()
    let activeFilterGate = TestSuspension()
    let deadlineGate = TestSuspension()
    defer {
      activePrefGate.release()
      activeFilterGate.release()
      deadlineGate.release()
    }

    let prefStoreBox = Mutex<ControlledInitialPreferenceStore?>(nil)
    let filterStoreBox = Mutex<ControlledInitialFilterStore?>(nil)
    let slowRule = FilterRule(
      id: "slow-rule", order: 0, expression: FilterExpression(kind: .keyword, source: "delayed"))

    let fixture = try await AssemblyFixture.make(
      preferenceStore: { persistence in
        let store = ControlledInitialPreferenceStore(
          base: PreferenceStore(persistence: persistence),
          gates: [activeID: activePrefGate])
        prefStoreBox.withLock { $0 = store }
        return store
      },
      filterStore: { persistence in
        let store = ControlledInitialFilterStore(
          base: FilterRuleStore(persistence: persistence),
          gates: [activeID: activeFilterGate],
          overrides: [
            activeID: StoredFilterRules(
              local: [slowRule], bundles: [], unreadableSources: [], hardLabor: .disabled)
          ])
        filterStoreBox.withLock { $0 = store }
        return store
      })
    defer { fixture.clean() }

    let prefStore = try #require(prefStoreBox.withLock { $0 })
    let filterStore = try #require(filterStoreBox.withLock { $0 })
    let snapshot = try #require(fixture.service.current)
    let active = try #require(snapshot.accounts.first { $0.id == activeID }?.reference)

    let rawStore = PreferenceStore(persistence: fixture.persistence)
    _ = try await rawStore.write(
      "latest", key: .homeSort, scope: .account(active.id), owner: active)

    fixture.environment.bindInitialSnapshot(snapshot)
    let deadlineEntered = TestEvents<Duration>()
    let waitTask = Task {
      try await fixture.environment.waitForInitialActiveAccountRead { budget in
        deadlineEntered.send(budget)
        try await deadlineGate.wait()
      }
    }

    _ = try await prefStore.entered.next(where: { $0 == active })
    _ = try await filterStore.entered.next(where: { $0 == active })
    #expect(try await deadlineEntered.next() == ReadingEnvironment.initialActiveAccountReadBudget)

    deadlineGate.release()
    try await waitTask.value

    let rootPreferences = fixture.environment.core.preferences
    let activeScope = try #require(fixture.environment.scope(ifPresentFor: active))
    #expect(rootPreferences.accountState == .loading)
    #expect(activeScope.settings.preferences.accountState == .loading)
    #expect(activeScope.settings.filters.state == .loading)
    #expect(!activeScope.settings.filters.filters.settled)

    // Slow reads must stay alive after budget expiry and still land cleanly on the slow path.
    activePrefGate.release()
    activeFilterGate.release()
    await expectObservation {
      rootPreferences.accountState == .ready
        && activeScope.settings.preferences.accountState == .ready
        && activeScope.settings.filters.state == .ready
        && activeScope.settings.filters.filters.settled
    }
    #expect(rootPreferences.homeSort(for: active) == .latest)
    #expect(activeScope.settings.preferences.homeSort(for: active) == .latest)
    #expect(activeScope.settings.filters.local.map(\.id) == ["slow-rule"])
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func waitForInitialActiveAccountReadExitsImmediatelyOnFailureAndPreservesRetry() async throws {
    let activeID = AccountID(userID: "100101")
    let activePrefGate = TestSuspension()
    let activeFilterGate = TestSuspension()
    let neverFires = TestSuspension()
    defer {
      activePrefGate.release()
      activeFilterGate.release()
      neverFires.release()
    }

    let prefStoreBox = Mutex<ControlledInitialPreferenceStore?>(nil)
    let filterStoreBox = Mutex<ControlledInitialFilterStore?>(nil)
    let retryRule = FilterRule(
      id: "retry-rule", order: 0, expression: FilterExpression(kind: .keyword, source: "recovered"))

    let fixture = try await AssemblyFixture.make(
      preferenceStore: { persistence in
        let store = ControlledInitialPreferenceStore(
          base: PreferenceStore(persistence: persistence),
          gates: [activeID: activePrefGate],
          failing: [activeID])
        prefStoreBox.withLock { $0 = store }
        return store
      },
      filterStore: { persistence in
        let store = ControlledInitialFilterStore(
          base: FilterRuleStore(persistence: persistence),
          gates: [activeID: activeFilterGate],
          failing: [activeID],
          overrides: [
            activeID: StoredFilterRules(
              local: [retryRule], bundles: [], unreadableSources: [], hardLabor: .disabled)
          ])
        filterStoreBox.withLock { $0 = store }
        return store
      })
    defer { fixture.clean() }

    let prefStore = try #require(prefStoreBox.withLock { $0 })
    let filterStore = try #require(filterStoreBox.withLock { $0 })
    let snapshot = try #require(fixture.service.current)
    let active = try #require(snapshot.accounts.first { $0.id == activeID }?.reference)

    let rawStore = PreferenceStore(persistence: fixture.persistence)
    _ = try await rawStore.write(
      "latest", key: .homeSort, scope: .account(active.id), owner: active)

    fixture.environment.bindInitialSnapshot(snapshot)
    let deadlineEntered = TestEvents<Void>()
    let waitTask = Task {
      try await fixture.environment.waitForInitialActiveAccountRead { _ in
        deadlineEntered.send(())
        try await neverFires.wait()
      }
    }

    _ = try await prefStore.entered.next(where: { $0 == active })
    _ = try await filterStore.entered.next(where: { $0 == active })
    _ = try await deadlineEntered.next()

    activePrefGate.release()
    activeFilterGate.release()
    try await waitTask.value

    let rootPreferences = fixture.environment.core.preferences
    let activeScope = try #require(fixture.environment.scope(ifPresentFor: active))
    #expect(rootPreferences.accountState == .failed)
    #expect(activeScope.settings.preferences.accountState == .failed)
    #expect(activeScope.settings.filters.state == .failed)
    #expect(activeScope.settings.filters.filters.settled)

    await prefStore.setFailing(false, for: active.id)
    await prefStore.setGate(nil, for: active.id)
    await filterStore.setFailing(false, for: active.id)
    await filterStore.setGate(nil, for: active.id)
    rootPreferences.retryAccount()
    activeScope.settings.preferences.retryAccount()
    activeScope.settings.filters.retry()

    await expectObservation {
      rootPreferences.accountState == .ready
        && activeScope.settings.preferences.accountState == .ready
        && activeScope.settings.filters.state == .ready
        && activeScope.settings.filters.filters.settled
    }
    #expect(rootPreferences.homeSort(for: active) == .latest)
    #expect(activeScope.settings.preferences.homeSort(for: active) == .latest)
    #expect(activeScope.settings.filters.local.map(\.id) == ["retry-rule"])
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func waitForInitialActiveAccountReadCancelsImmediatelyWithoutWaitingForSlowReadsOrDeadline()
    async throws
  {
    let activeID = AccountID(userID: "100101")
    let activePrefGate = TestSuspension()
    let activeFilterGate = TestSuspension()
    let neverFires = TestSuspension()
    defer {
      activePrefGate.release()
      activeFilterGate.release()
      neverFires.release()
    }

    let prefStoreBox = Mutex<ControlledInitialPreferenceStore?>(nil)
    let filterStoreBox = Mutex<ControlledInitialFilterStore?>(nil)

    let fixture = try await AssemblyFixture.make(
      preferenceStore: { persistence in
        let store = ControlledInitialPreferenceStore(
          base: PreferenceStore(persistence: persistence),
          gates: [activeID: activePrefGate])
        prefStoreBox.withLock { $0 = store }
        return store
      },
      filterStore: { persistence in
        let store = ControlledInitialFilterStore(
          base: FilterRuleStore(persistence: persistence),
          gates: [activeID: activeFilterGate])
        filterStoreBox.withLock { $0 = store }
        return store
      })
    defer { fixture.clean() }

    let prefStore = try #require(prefStoreBox.withLock { $0 })
    let filterStore = try #require(filterStoreBox.withLock { $0 })
    let snapshot = try #require(fixture.service.current)
    let active = try #require(snapshot.accounts.first { $0.id == activeID }?.reference)

    fixture.environment.bindInitialSnapshot(snapshot)
    let activeScope = try #require(fixture.environment.scope(ifPresentFor: active))
    let deadlineEntered = TestEvents<Void>()
    let deadlineCancelled = TestEvents<Void>()
    let waitTask = Task {
      try await fixture.environment.waitForInitialActiveAccountRead { _ in
        deadlineEntered.send(())
        do {
          try await neverFires.wait()
        } catch is CancellationError {
          deadlineCancelled.send(())
          throw CancellationError()
        }
      }
    }

    _ = try await prefStore.entered.next(where: { $0 == active })
    _ = try await filterStore.entered.next(where: { $0 == active })
    _ = try await deadlineEntered.next()

    waitTask.cancel()
    await #expect(throws: CancellationError.self) {
      try await waitTask.value
    }
    _ = try await deadlineCancelled.next()

    fixture.environment.invalidateScopes()
    #expect(fixture.environment.activeScope == nil)
    #expect(fixture.environment.core.preferences.account == nil)
    #expect(activeScope.settings.preferences.account == nil)
    #expect(activeScope.settings.filters.isInvalidated)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func waitForInitialActiveAccountReadSkipsWaitingWithoutActiveAccount() async throws {
    let fixture = try await AssemblyFixture.make(signInAccounts: false)
    defer { fixture.clean() }
    let snapshot = try #require(fixture.service.current)
    #expect(snapshot.accounts.isEmpty)
    #expect(snapshot.activeAccount == nil)

    fixture.environment.bindInitialSnapshot(snapshot)
    let deadlineCalled = Mutex(false)
    try await fixture.environment.waitForInitialActiveAccountRead { _ in
      deadlineCalled.withLock { $0 = true }
    }
    #expect(fixture.environment.activeScope == nil)
    #expect(!deadlineCalled.withLock { $0 })
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func filterRulesInitialLoadWaiterIgnoresQueuedSaveAndRetry() async throws {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "100199"), sessionGeneration: 1)
    let saveGate = TestSuspension()
    let retryReadGate = TestSuspension()
    defer {
      saveGate.release()
      retryReadGate.release()
    }

    let store = ControlledInitialFilterStore(
      base: FilterRuleStore(persistence: persistence),
      overrides: [
        owner.id: StoredFilterRules(
          local: [], bundles: [], unreadableSources: [], hardLabor: .disabled)
      ],
      saveGates: [owner.id: saveGate])
    let model = FilterRulesModel(store: store, owner: owner)
    await expectObservation { model.state == .ready && model.filters.settled }
    #expect(!model.hasPendingInitialLoad)

    #expect(model.add(FilterExpression(kind: .keyword, source: "queued-save")))
    _ = try await store.saveEntered.next(where: { $0 == owner })
    #expect(model.saving)
    #expect(!model.hasPendingInitialLoad)

    let slowStore = ControlledInitialFilterStore(
      base: FilterRuleStore(persistence: persistence),
      gates: [owner.id: retryReadGate])
    let slowModel = FilterRulesModel(store: slowStore, owner: owner)
    _ = try await slowStore.entered.next(where: { $0 == owner })
    #expect(slowModel.hasPendingInitialLoad)
    slowModel.retry()
    #expect(!slowModel.hasPendingInitialLoad)
  }
}
