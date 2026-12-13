import Foundation
import RoostDomain
import RoostIdentity
import Testing

struct SessionTests {
  private let first = AccountID(userID: "synthetic-a")
  private let second = AccountID(userID: "synthetic-b")

  private func add(_ account: AccountID, to registry: SessionRegistry) async throws -> AccountRef {
    let login = try await registry.beginLogin()
    let reference = try await registry.prepareLogin(login, account: account)
    try await registry.completeLogin(
      login, registration: AccountRegistration(id: account, loginContextID: login.contextID),
      cookieRevision: 1)
    try await registry.activateLocalSession(reference)
    return reference
  }

  private func emptyRegistry() async throws -> SessionRegistry {
    let registry = SessionRegistry()
    try await registry.restore([], active: nil)
    return registry
  }

  @Test func loadingAndDuplicateRestorationDoNotLookLikeAnEmptyReadyAccount() async throws {
    let registry = SessionRegistry()
    #expect(await registry.snapshot().initialized == false)
    await #expect(throws: SessionError.self) { try await registry.beginLogin() }
    try await registry.restore([], active: nil)
    await #expect(throws: SessionError.self) { try await registry.restore([], active: nil) }
  }

  @Test func test_SESSION_01_lateLoginCannotCommitAfterAccountSelection() async throws {
    let registry = try await emptyRegistry()
    _ = try await add(first, to: registry)
    _ = try await add(second, to: registry)
    let login = try await registry.beginLogin(target: first)
    _ = try await registry.prepareLogin(login, account: first)
    try await registry.select(first)
    try await registry.select(second)
    let before = await registry.snapshot()
    await #expect(throws: SessionError.self) {
      try await registry.completeLogin(
        login, registration: AccountRegistration(id: first, loginContextID: login.contextID),
        cookieRevision: 2)
    }
    #expect(await registry.snapshot() == before)
    #expect(before.activeAccount == second)
    #expect(before.accounts.count == 2)
  }

  @Test func switchingCancelsPageWorkButKeepsBackgroundOwnershipInCapturedPartition() async throws {
    let registry = try await emptyRegistry()
    _ = try await add(first, to: registry)
    _ = try await add(second, to: registry)
    try await registry.select(first)
    let page = try await registry.beginRequest(account: first)
    let background = try await registry.beginRequest(account: first, scope: .background)
    try await registry.select(second)
    await #expect(throws: SessionError.self) { try await registry.validate(page) }
    try await registry.validate(background)
    #expect(background.lease.credential.account.id == first)
    await #expect(throws: SessionError.self) { try await registry.beginRequest(account: first) }
  }

  @Test func routineSwitchKeepsDepartingGenerationWhileReloginRotatesIt() async throws {
    let registry = try await emptyRegistry()
    let firstReference = try await add(first, to: registry)
    _ = try await add(second, to: registry)
    try await registry.select(first)
    let page = try await registry.beginRequest(account: first)
    try await registry.select(second)
    try await registry.select(first)
    let afterRoundTrip = await registry.snapshot()
    #expect(afterRoundTrip.accounts.first { $0.id == first }?.reference == firstReference)
    // The switch cancelled the page lease, so its late response still cannot commit.
    await #expect(throws: SessionError.self) { try await registry.validate(page) }
    try await registry.validate(try await registry.beginRequest(account: first))

    let relogin = try await add(first, to: registry)
    #expect(relogin.sessionGeneration > firstReference.sessionGeneration)
  }

  @Test func test_SESSION_02_corruptAccountDoesNotDisableHealthyAccount() async throws {
    let registry = SessionRegistry()
    let healthy = CredentialRef(
      account: AccountRef(id: second, sessionGeneration: 10), audience: .xWeb, mode: .cookie,
      revision: 1)
    try await registry.restore(
      [
        RestoredSession(
          registration: AccountRegistration(id: first, loginContextID: UUID()), credential: nil,
          diagnostic: .corruptCredential),
        RestoredSession(
          registration: AccountRegistration(id: second, loginContextID: UUID()), credential: healthy
        ),
      ], active: second)
    try await registry.activateLocalSession(healthy.account)
    _ = try await registry.beginRequest(account: second)
    await #expect(throws: SessionError.self) {
      try await registry.beginRequest(account: first, scope: .background)
    }
    #expect(
      await registry.snapshot().accounts.first { $0.id == first }?.status
        == .recoverableInvalidSession)
  }

  /// Only an account that waited on the keychain comes back in place once its credential reads;
  /// a damaged one still has to sign in again.
  @Test func unavailableSessionRecoversInPlaceButDamagedOneDoesNot() async throws {
    let registry = SessionRegistry()
    try await registry.restore(
      [
        RestoredSession(
          registration: AccountRegistration(id: first, loginContextID: UUID()), credential: nil,
          diagnostic: .credentialUnavailable),
        RestoredSession(
          registration: AccountRegistration(id: second, loginContextID: UUID()), credential: nil,
          diagnostic: .corruptCredential),
      ], active: first)
    func credential(_ account: AccountID) -> CredentialRef {
      CredentialRef(
        account: AccountRef(id: account, sessionGeneration: 3), audience: .xWeb, mode: .cookie,
        revision: 2)
    }
    await #expect(throws: SessionError.self) {
      try await registry.recoverUnavailableSession(credential(second))
    }
    let reference = try await registry.recoverUnavailableSession(credential(first))
    #expect(reference == AccountRef(id: first, sessionGeneration: 3))
    let accounts = await registry.snapshot().accounts
    #expect(accounts.first { $0.id == first }?.status == .ready)
    #expect(accounts.first { $0.id == first }?.diagnostic == nil)
    #expect(accounts.first { $0.id == second }?.status == .recoverableInvalidSession)
    let request = try await registry.beginRequest(account: first)
    #expect(request.lease.credential.revision == 2)
    // A second try finds nothing left to recover.
    await #expect(throws: SessionError.self) {
      try await registry.recoverUnavailableSession(credential(first))
    }
  }

  @Test func test_SESSION_06_removalCancelsAllTasksAndOnlyConfirmsLocalRemoval() async throws {
    let registry = try await emptyRegistry()
    _ = try await add(first, to: registry)
    _ = try await add(second, to: registry)
    let background = try await registry.beginRequest(account: first, scope: .background)
    let removal = try await registry.beginRemoval(first)
    await #expect(throws: SessionError.self) { try await registry.validate(background) }
    try await registry.removalFailed(removal)
    await #expect(throws: SessionError.self) { try await registry.beginLogin(target: first) }
    #expect(try await registry.beginRemoval(first) == removal)
    #expect(try await registry.completeRemoval(removal) == .localRemoved(first))
    let snapshot = await registry.snapshot()
    #expect(snapshot.accounts.map(\.id) == [second])
    #expect(snapshot.activeAccount == second)
    _ = try await registry.beginRequest(account: second)
  }

  @Test func loginIdentityCannotChangeWithinAReservedSlot() async throws {
    let registry = try await emptyRegistry()
    let login = try await registry.beginLogin()
    let reference = try await registry.prepareLogin(login, account: first)
    #expect(try await registry.prepareLogin(login, account: first) == reference)
    await #expect(throws: SessionError.self) {
      try await registry.prepareLogin(login, account: second)
    }
    await registry.cancelLogin(login)
    await #expect(throws: SessionError.self) { try await registry.validateLogin(login) }
  }

  @Test func removalCannotBeUndoneByAnUnidentifiedOldLogin() async throws {
    let registry = try await emptyRegistry()
    _ = try await add(first, to: registry)
    let unidentified = try await registry.beginLogin()
    let removal = try await registry.beginRemoval(first)
    _ = try await registry.completeRemoval(removal)
    await #expect(throws: SessionError.self) {
      try await registry.prepareLogin(unidentified, account: first)
    }
    // Another account's pending login is not invalidated by removing the first account.
    _ = try await registry.prepareLogin(unidentified, account: second)
  }

  @Test func secondaryPostWindowKeepsAccountVisibleAcrossMainWindowSwitchUntilClosedOrRemoved()
    async throws
  {
    let registry = try await emptyRegistry()
    _ = try await add(first, to: registry)
    _ = try await add(second, to: registry)
    try await registry.select(first)
    let sceneID = UUID()
    await registry.registerWindowAccount(first, sceneID: sceneID)
    let firstPage = try await registry.beginRequest(account: first)

    // Switching the main window to `second` keeps `first` visible and its page requests valid.
    try await registry.select(second)
    let afterSwitch = await registry.snapshot()
    #expect(afterSwitch.activeAccount == second)
    #expect(afterSwitch.secondaryActiveAccounts == [first])
    #expect(afterSwitch.isAccountVisible(first))
    #expect(afterSwitch.isAccountVisible(second))
    try await registry.validate(firstPage)
    let concurrentFirst = try await registry.beginRequest(account: first)
    let concurrentSecond = try await registry.beginRequest(account: second)
    try await registry.validate(concurrentFirst)
    try await registry.validate(concurrentSecond)

    // Unregistering the secondary post window cancels `first`'s page leases and advances its
    // session generation so late responses never land even if `first` is re-selected later.
    let genBeforeClose = try #require(
      afterSwitch.accounts.first { $0.id == first }?.reference.sessionGeneration)
    await registry.unregisterWindowAccount(sceneID: sceneID)
    let afterClose = await registry.snapshot()
    let genAfterClose = try #require(
      afterClose.accounts.first { $0.id == first }?.reference.sessionGeneration)
    #expect(genAfterClose > genBeforeClose)
    #expect(afterClose.secondaryActiveAccounts.isEmpty)
    #expect(!afterClose.isAccountVisible(first))
    await #expect(throws: SessionError.self) { try await registry.validate(firstPage) }
    await #expect(throws: SessionError.self) { try await registry.beginRequest(account: first) }
    try await registry.validate(concurrentSecond)
    try await registry.select(first)
    await #expect(throws: SessionError.self) { try await registry.validate(firstPage) }
  }
}
