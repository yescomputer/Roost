import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform

public struct ReviewedUserActionCatalog: Sendable {
  public init() {}
  public func action(_ action: UserAction, browser: BrowserProfile) -> FollowRequestProfile? {
    try? ReviewedFollowCatalog.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == action.contractID && $0.channel == .web && $0.encoding == .form
      }, browser: browser)
  }
}

/// X's HTTP 200 response names the target user; that acknowledgement confirms the change, which
/// is installed without reading the relationship again. `refresh` stays the read-only recovery.
public struct LiveUserActions: UserActionPerforming {
  private let reader: any UserRelationshipReading
  private let sender: LiveRequestSender
  private let catalog = ReviewedUserActionCatalog()

  public init(
    context: LiveRequestContext,
    reader: any UserRelationshipReading
  ) {
    self.reader = reader
    sender = context.sender
  }

  public func change(_ action: UserAction, user: UserIdentity, owner: AccountRef) async throws
    -> UserActionResult
  {
    guard user.userID != owner.id.userID,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.action(action, browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw UserActionError.unavailable }
    // Writes are sent once, including when a challenge or an uncertain response interrupts one.
    try await send(action, user: user, owner: owner, profile: profile, browser: browser)
    return try await reader.confirm(action.field, value: action.desired, user: user, owner: owner)
  }

  public func refresh(user: UserIdentity, owner: AccountRef) async throws -> UserActionResult {
    guard user.userID != owner.id.userID else { throw UserActionError.unavailable }
    return try await reader.relationship(user: user, owner: owner)
  }

  private func send(
    _ action: UserAction, user: UserIdentity, owner: AccountRef, profile: FollowRequestProfile,
    browser: BrowserProfile
  ) async throws {
    let endpoint = profile.endpoint
    let body = try profile.body(user.userID)
    let contentType = profile.contentType
    try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { record(action, endpoint: endpoint, failure: $0, httpStatus: $1) },
      build: { .post(endpoint.baseURL, body: body, contentType: contentType) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200,
          envelope.data?.at(["id_str"])?.stringValue == user.userID
        else { throw UserActionError.unconfirmed }
      })
  }

  private func record(
    _ action: UserAction, endpoint: PipelineEndpoint, failure: (any Error)?, httpStatus: Int?
  ) {
    sender.recordUserAction(
      contractID: endpoint.key.contractID, action: action.rawValue, failure: failure,
      status: httpStatus)
  }
}
