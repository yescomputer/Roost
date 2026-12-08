public import Foundation
public import RoostIdentity
public import RoostMedia

/// Timeline image URLs are fetched anonymously (`httpShouldHandleCookies = false`); the account
/// reference only scopes local ownership and cache access. Session currency is checked
/// synchronously against the shared credential authority, so a load neither waits for the main
/// actor or the Cookie jar nor fails when the account's Cookies rotate. Cookie-authenticated DM
/// resources need a separate reviewed adapter.
public struct AccountImageAuthorization: ImageAuthorizing {
  private let authority: CredentialRevisionAuthority
  public init(service: AccountService) { authority = service.credentialAuthority }
  /// Requests carry no headers of their own, for either access.
  public func staticRequestHeaderNames(_ access: ImageAccess) -> Set<String>? { [] }

  public func validate(_ access: ImageAccess, credential: CredentialRef?) async throws {
    if access == .publicResource {
      try await PublicImageAuthorization().validate(access, credential: credential)
      return
    }
    guard case .account(let owner) = access, credential.map({ $0 == Self.tag(owner) }) ?? true
    else { throw ImageLoadError.invalidAuthorization }
    try Task.checkCancellation()
    guard authority.isSessionCurrent(account: owner) else { throw OwnershipError.superseded }
  }

  public func request(url: URL, access: ImageAccess) async throws -> AuthorizedImageRequest {
    if access == .publicResource {
      return try await PublicImageAuthorization().request(url: url, access: access)
    }
    guard case .account(let owner) = access, url.scheme?.lowercased() == "https", url.user == nil,
      url.password == nil
    else { throw ImageLoadError.invalidAuthorization }
    try await validate(access, credential: nil)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    return AuthorizedImageRequest(request: request, credential: Self.tag(owner))
  }

  /// The ownership tag of an anonymous account-scoped load: it carries no Cookie revision.
  static func tag(_ owner: AccountRef) -> CredentialRef {
    CredentialRef(account: owner, audience: .xWeb, mode: .anonymous, revision: 0)
  }
}
