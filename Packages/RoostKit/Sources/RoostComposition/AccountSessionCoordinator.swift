import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostUI

/// Maintains one immutable `AccountScope` per signed-in `AccountRef`.
///
/// Scopes are created on first admission and destroyed only when an account signs out, is removed,
/// or its `sessionGeneration` advances. Switching the main window's active account never tears
/// down another signed-in account's scope.
@MainActor @Observable final class AccountSessionCoordinator {
  @ObservationIgnored private let makeScope: (AccountRef?) -> AccountScope
  private(set) var scopes: [AccountID: AccountScope] = [:]
  private(set) var activeAccountID: AccountID?

  init(makeScope: @escaping (AccountRef?) -> AccountScope) {
    self.makeScope = makeScope
  }

  var activeScope: AccountScope? {
    activeAccountID.flatMap { scopes[$0] }
  }

  func scope(ifPresentFor owner: AccountRef) -> AccountScope? {
    guard let existing = scopes[owner.id], existing.owner == owner else { return nil }
    return existing
  }

  func scope(for owner: AccountRef) -> AccountScope {
    if let existing = scopes[owner.id], existing.owner == owner {
      return existing
    }
    scopes[owner.id]?.invalidate()
    let created = makeScope(owner)
    scopes[owner.id] = created
    return created
  }

  func synchronize(_ snapshot: SessionSnapshot) {
    let validAccounts = snapshot.accounts.filter { $0.status != .signingOut }
    let validByID = Dictionary(uniqueKeysWithValues: validAccounts.map { ($0.id, $0.reference) })
    for id in Array(scopes.keys) where validByID[id] == nil {
      scopes.removeValue(forKey: id)?.invalidate()
    }
    for (id, reference) in validByID {
      if let existing = scopes[id], existing.owner == reference {
        continue
      }
      scopes[id]?.invalidate()
      scopes[id] = makeScope(reference)
    }
    if let active = snapshot.activeAccount, validByID[active] != nil {
      activeAccountID = active
    } else {
      activeAccountID = nil
    }
  }
}
