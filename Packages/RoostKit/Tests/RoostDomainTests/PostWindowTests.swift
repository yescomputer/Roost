import Foundation
import RoostIdentity
import Testing

@testable import RoostDomain

struct PostWindowTests {
  private let a = AccountRegistration(id: AccountID(userID: "a"), loginContextID: UUID())
  private let b = AccountRegistration(id: AccountID(userID: "b"), loginContextID: UUID())
  private func route() throws -> PostWindowRoute {
    try #require(PostWindowRoute(registration: a, post: PostIdentity(postID: "opaque-post")))
  }
  private func account(
    _ registration: AccountRegistration, generation: UInt64 = 1, status: SessionStatus = .ready
  ) -> AccountSessionSnapshot {
    AccountSessionSnapshot(
      registration: registration,
      reference: AccountRef(id: registration.id, sessionGeneration: generation),
      status: status, diagnostic: nil)
  }
  private func snapshot(_ accounts: [AccountSessionSnapshot], active: AccountID?) -> SessionSnapshot
  {
    SessionSnapshot(
      revision: 1, initialized: true, accounts: accounts, activeAccount: active, logins: [])
  }
  @Test func restorationCarriesOnlyVersionedAccountRegistrationAndPostIdentity() throws {
    let value = try route()
    let encoded = try JSONEncoder().encode(value)
    #expect(try JSONDecoder().decode(PostWindowRoute.self, from: encoded) == value)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(Set(object.keys) == ["version", "account", "registrationID", "post"])
    var future = object
    future["version"] = 2
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(
        PostWindowRoute.self, from: JSONSerialization.data(withJSONObject: future))
    }
  }
  @Test func matchingRegistrationResolvesCurrentGenerationWithoutStoringOldLeases() throws {
    let value = try route()
    let renewed = account(a, generation: 12)
    #expect(
      PostWindowAdmission.resolve(value, in: snapshot([renewed], active: a.id))
        == .ready(renewed.reference))
  }
  @Test func switchingMainWindowAccountKeepsOtherSignedInPostWindowReady() throws {
    let value = try route()
    let state = snapshot([account(a), account(b)], active: b.id)
    #expect(
      PostWindowAdmission.resolve(value, in: state)
        == .ready(AccountRef(id: a.id, sessionGeneration: 1)))
    #expect(state.activeAccount == b.id)
    let back = snapshot([account(a, generation: 3), account(b)], active: a.id)
    #expect(
      PostWindowAdmission.resolve(value, in: back)
        == .ready(AccountRef(id: a.id, sessionGeneration: 3)))
  }
  @Test func removedReplacedAndSigningOutAccountsNeverRestoreOldWindows() throws {
    let value = try route()
    #expect(
      PostWindowAdmission.resolve(value, in: snapshot([account(b)], active: b.id)) == .unavailable)
    let replacement = AccountRegistration(id: a.id, loginContextID: UUID())
    #expect(
      PostWindowAdmission.resolve(value, in: snapshot([account(replacement)], active: a.id))
        == .unavailable)
    #expect(
      PostWindowAdmission.resolve(
        value, in: snapshot([account(a, status: .signingOut)], active: a.id)) == .unavailable)
    #expect(
      PostWindowAdmission.resolve(
        value, in: snapshot([account(a, status: .recoverableInvalidSession)], active: a.id))
        == .unavailable)
    #expect(
      PostWindowAdmission.resolve(
        value, in: snapshot([account(a, status: .initializing)], active: a.id)) == .loading)
  }
  @Test func missingRestorationAndUninitializedSessionsHaveNoActiveAccountFallback() throws {
    #expect(
      PostWindowAdmission.resolve(nil, in: snapshot([account(a)], active: a.id)) == .unavailable)
    #expect(PostWindowAdmission.resolve(try route(), in: nil) == .loading)
    #expect(PostWindowRoute(registration: a, post: PostIdentity(postID: "")) == nil)
  }
}
