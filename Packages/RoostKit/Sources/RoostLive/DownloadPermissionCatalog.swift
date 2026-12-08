import RoostContracts
import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostProtocol

/// Saving asks for one new focal detail. A failed check waits for an explicit user retry.
public struct DownloadPermissionCatalog: TimelineRequestCatalog {
  public init() {}
  public func profile(for query: QueryIdentity, browser: BrowserProfile) -> TimelineRequestProfile?
  {
    guard query.timeline == .post, let post = query.owner, !post.isEmpty else { return nil }
    return try? ReviewedTimelineCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xgql440Web1), browser: browser,
      maximumRedirectHops: 0, maximumAttempts: 1
    ) { request in
      guard request.query == query, request.direction == .refresh else {
        throw TimelineReadError.unconfigured
      }
      return ["focalTweetId": .string(post)]
    }
  }
}
