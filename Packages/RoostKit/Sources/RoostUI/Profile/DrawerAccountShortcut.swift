import Foundation
package import RoostDomain
package import RoostIdentity

/// Another signed-in account offered at the top of the account drawer, beside the current one.
nonisolated package struct DrawerAccountShortcut: Equatable, Identifiable, Sendable {
  package enum Action: Equatable, Sendable {
    /// Ready to use: choosing it switches to it at once.
    case switchAccount
    /// It needs signing in again, is being prepared or is being removed: the account panel
    /// says so and offers what can be done.
    case openPanel
  }

  package let account: AccountSessionSnapshot
  package let action: Action
  package var id: AccountID { account.id }

  /// How many other accounts the drawer shows; the rest are in the account panel.
  package static let limit = 2

  /// The first other accounts in the account panel's order.
  package static func shortcuts(
    in accounts: [AccountSessionSnapshot], current: AccountID
  ) -> [DrawerAccountShortcut] {
    accounts.lazy.filter { $0.id != current }.prefix(limit).map {
      DrawerAccountShortcut(account: $0, action: $0.status == .ready ? .switchAccount : .openPanel)
    }
  }

  /// One letter that tells the account's placeholder from another's while it has no picture.
  package static func initial(username: String?, name: String?) -> String {
    for candidate in [username, name] {
      if let letter = candidate?.trimmingCharacters(in: .whitespacesAndNewlines).first {
        return String(letter).uppercased()
      }
    }
    return "?"
  }
}
