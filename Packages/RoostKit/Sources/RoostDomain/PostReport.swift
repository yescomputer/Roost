public import Foundation
public import RoostIdentity

/// An explicit handoff to X's own reporting UI. Roost has no report-submission contract.
public struct PostReportPage: Sendable, Equatable {
  public let target: PostManagementTarget
  public let url: URL
  public init(target: PostManagementTarget, url: URL) throws {
    guard Self.allows(url, post: target.post) else { throw PostManagementError.unavailable }
    self.target = target
    self.url = url
  }
  /// Keep the official window on the same post. Categories are handled by X's page;
  /// unrelated navigation, payments, other posts and popups do not become app destinations.
  public static func allows(_ url: URL, post: PostIdentity) -> Bool {
    guard url.scheme == "https", url.host == "x.com", url.port == nil,
      url.user == nil, url.password == nil
    else { return false }
    return LinkResolver.resolve(url) == .route(.post(post))
  }
}
