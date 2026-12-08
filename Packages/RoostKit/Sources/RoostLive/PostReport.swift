public import RoostDomain
import RoostIdentity
import RoostPlatform

/// The report target is the canonical `https://x.com/i/status/<id>` address, opened in X's own
/// page without a detail read first, so a post behind a content warning can be reported too.
/// There is deliberately no automatic category selection, submit request or retry queue.
public struct LivePostReportPreparation: PostReportPreparing {
  public init() {}
  public func prepare(_ target: PostManagementTarget) async throws -> PostReportPage {
    guard target.post.provider == target.owner.id.provider, !target.post.postID.isEmpty,
      let url = CanonicalLink.post(target.post, username: nil)
    else { throw PostManagementError.unavailable }
    return try PostReportPage(target: target, url: url)
  }
}
