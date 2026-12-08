import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct LiveProfileDetails: ProfileDetailsReading {
  let sender: LiveRequestSender
  public init(context: LiveRequestContext) { sender = context.sender }
  public func about(_ target: UserIdentity, username: String, owner: AccountRef) async throws
    -> AccountAbout
  {
    guard !target.userID.isEmpty, !username.isEmpty, target.provider == owner.id.provider,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.xgql437Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 2,
        values: { _ in ["screenName": .string(username)] })
    else { throw PostManagementError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: EntityLookup.userByUsername(username).queryIdentity(account: owner.id),
        direction: .refresh, cursor: nil))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, readNotBefore: .now, challengePolicy: .recoverAndReplay,
      record: { _, _ in },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw PostActionDecodeError.incomplete }
        return try AccountAbout.decode(data, user: target, username: username)
      })
  }
  public func followingContext(_ target: UserIdentity, cursor: String? = nil, owner: AccountRef)
    async throws -> FollowingContextPage
  {
    guard !target.userID.isEmpty, target.userID != owner.id.userID,
      target.provider == owner.id.provider,
      let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(.xRest13Web1),
      let baseURL = record.baseURL
    else { throw PostManagementError.unavailable }
    let profile = try ReviewedTypeaheadCatalog.make(record, url: baseURL, browser: browser)
    var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
    components?.queryItems =
      profile.fixedQuery + [
        URLQueryItem(name: "user_id", value: target.userID),
        URLQueryItem(name: "cursor", value: cursor ?? "-1"),
      ]
    guard let url = components?.url else { throw PostManagementError.unavailable }
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, readNotBefore: .now, challengePolicy: .recoverAndReplay,
      record: { _, _ in },
      build: { URLRequest(url: url) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw PostActionDecodeError.incomplete }
        return try FollowingContextPage.decode(data, owner: owner, target: target)
      })
  }
}
