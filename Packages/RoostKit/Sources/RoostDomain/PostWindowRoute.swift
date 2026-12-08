public import Foundation
public import RoostIdentity

/// Small scene-restoration value. The registration identity prevents a removed/re-added account
/// from silently inheriting an old window; session generations are resolved fresh on admission.
public struct PostWindowRoute: Sendable, Hashable, Codable {
  public static let windowID = "post-detail"
  public let account: AccountID
  public let registrationID: UUID
  public let post: PostIdentity
  public init?(registration: AccountRegistration, post: PostIdentity) {
    guard !registration.id.userID.isEmpty, CanonicalLink.post(post, username: nil) != nil else {
      return nil
    }
    account = registration.id
    registrationID = registration.loginContextID
    self.post = post
  }
  private enum CodingKeys: String, CodingKey { case version, account, registrationID, post }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    guard try values.decode(Int.self, forKey: .version) == 1 else {
      throw DecodingError.dataCorruptedError(
        forKey: .version, in: values, debugDescription: "Unsupported post window version")
    }
    account = try values.decode(AccountID.self, forKey: .account)
    registrationID = try values.decode(UUID.self, forKey: .registrationID)
    post = try values.decode(PostIdentity.self, forKey: .post)
    guard !account.userID.isEmpty, CanonicalLink.post(post, username: nil) != nil else {
      throw DecodingError.dataCorruptedError(
        forKey: .post, in: values, debugDescription: "Invalid post window identity")
    }
  }
  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(1, forKey: .version)
    try values.encode(account, forKey: .account)
    try values.encode(registrationID, forKey: .registrationID)
    try values.encode(post, forKey: .post)
  }
}

public enum PostWindowAdmission: Sendable, Equatable {
  case loading, unavailable
  case ready(AccountRef)

  public static func resolve(_ route: PostWindowRoute?, in snapshot: SessionSnapshot?) -> Self {
    guard let route else { return .unavailable }
    guard let snapshot, snapshot.initialized else { return .loading }
    guard
      let account = snapshot.accounts.first(where: {
        $0.id == route.account && $0.registration.loginContextID == route.registrationID
      })
    else { return .unavailable }
    switch account.status {
    case .ready:
      return .ready(account.reference)
    case .initializing:
      return .loading
    case .recoverableInvalidSession, .signingOut:
      return .unavailable
    }
  }
}
