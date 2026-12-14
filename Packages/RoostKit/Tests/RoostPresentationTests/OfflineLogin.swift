import Foundation
import RoostIdentity
import RoostPersistence

/// Completes a cookie login for `account` without any network: begin, install, commit, clean up.
func installOfflineLogin(_ account: AccountRef, in database: PersistenceActor) async throws {
  let context = UUID()
  try await database.beginLogin(account: account.id, contextID: context)
  try await database.installLogin(
    AccountMetadata(
      registration: AccountRegistration(id: account.id, loginContextID: context),
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
  try await database.commitLogin(contextID: context)
  try await database.finishLoginCleanup(contextID: context)
}

/// Signs in the first session of `userID` offline and returns its account.
@discardableResult
func installOfflineLogin(userID: String, in database: PersistenceActor) async throws -> AccountRef {
  let account = AccountRef(id: AccountID(userID: userID), sessionGeneration: 1)
  try await installOfflineLogin(account, in: database)
  return account
}
