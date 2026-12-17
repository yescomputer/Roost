import Foundation
import RoostIdentity
import RoostMedia

/// Shared media namespace identity helpers for account retention and cleanup.
extension PersistenceActor {
  static func mediaNamespace(_ account: AccountID) -> String {
    MediaByteKey(scope: .account(account), resource: "", variant: "").namespaceDigest
  }
  static let publicMediaNamespace = MediaByteKey(
    scope: .publicResource, resource: "", variant: ""
  ).namespaceDigest
}
