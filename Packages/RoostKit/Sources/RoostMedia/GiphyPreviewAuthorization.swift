public import Foundation
import RoostDomain
public import RoostIdentity
import RoostNetworking

/// A GIPHY preview is loaded without any X credential: no Authorization, no cookie, and no
/// redirect off the reviewed GIPHY media hosts. It is the only authorization a GIF preview may
/// use, so a preview can never borrow the account's session.
public struct GiphyPreviewAuthorization: ImageAuthorizing {
  public init() {}
  public func staticRequestHeaderNames(_ access: ImageAccess) -> Set<String>? { [] }

  public func validate(_ access: ImageAccess, credential: CredentialRef?) async throws {
    try Task.checkCancellation()
    guard access == .publicResource, credential == nil else {
      throw ImageLoadError.authenticationRequired
    }
  }

  public func request(url: URL, access: ImageAccess) async throws -> AuthorizedImageRequest {
    try await validate(access, credential: nil)
    guard GifMediaURL.parse(url.absoluteString) == url else {
      throw ImageLoadError.invalidAuthorization
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(nil, forHTTPHeaderField: "Authorization")
    request.setValue(nil, forHTTPHeaderField: "Cookie")
    return AuthorizedImageRequest(request: request, credential: nil)
  }

  /// A redirect must stay on a reviewed GIPHY media host; the original and the target are both
  /// checked, so a preview cannot hop to another origin.
  public func allowsRedirect(from: URL, to: URL, access: ImageAccess) async throws -> Bool {
    GifMediaURL.parse(from.absoluteString) == from
      && GifMediaURL.parse(to.absoluteString) == to
  }
}
