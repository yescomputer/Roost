import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostText

public enum CommunityPostIntent {
  static func acknowledgement(_ data: JSONValue) throws -> PostIdentity {
    guard let result = data.at(["create_tweet", "tweet_results", "result"]),
      let id = (result.at(["tweet"]) ?? result).at(["rest_id"])?.stringValue,
      !id.isEmpty, id.utf8.count <= 1024
    else { throw PublishingError.rejected }
    return PostIdentity(postID: id)
  }

  public static func matches(
    _ detail: ThreadPostDetail, post: PostIdentity, text: String, target: CommunityDraftTarget,
    owner: AccountRef
  ) -> Bool {
    target.isValid && detail.post == post && detail.communityID == target.id
      && detail.author.userID == owner.id.userID && detail.parent == nil
      && detail.replyAuthor == nil && detail.conversation == post && detail.mediaIDs.isEmpty
      && detail.matches(text: text, mediaIDs: [])
  }
}

public struct ReviewedCommunityPublishingCatalog: Sendable {
  public init() {}
  public static var enabled: Bool {
    EndpointRegistry.bundled.reviewed(.xgql317Web5) != nil
  }
  public static var photoVideoEnabled: Bool {
    EndpointRegistry.bundled.reviewed(PlannedEndpointID.xgql317Web11) != nil
  }

  public func createPhotoVideo(browser: BrowserProfile, mediaCount: Int)
    -> PublishingRequestProfile?
  {
    guard (2...4).contains(mediaCount),
      let record = EndpointRegistry.bundled.reviewed(PlannedEndpointID.xgql317Web11),
      record.operationName == "CreateTweet", record.profileVersion == 11,
      record.requestVariables == ["tweet_text", "media", "semantic_annotation_ids"],
      record.requiredRoots == ["create_tweet"], record.bodyFields == ["queryId"],
      (try? record.variables()) == [
        "broadcast": .bool(true), "disallowed_reply_options": .null,
        "semantic_annotation_options": .object(["source": .string("UniversalLink")]),
      ],
      let base = try? ReviewedPublishingCatalog.profile(record, browser: browser)
    else { return nil }
    return PublishingRequestProfile(
      endpoint: base.endpoint, bearer: base.bearer, transactionIDs: base.transactionIDs,
      requestHeaders: base.requestHeaders,
      payload: { values in
        try CommunityMediaRequest.validate(values, mediaCount: mediaCount)
        return try base.payload(values)
      })
  }

  public func create(browser: BrowserProfile) -> PublishingRequestProfile? {
    guard let record = EndpointRegistry.bundled.reviewed(.xgql317Web5),
      record.operationName == "CreateTweet", record.profileVersion == 5,
      record.requestVariables == ["tweet_text", "semantic_annotation_ids"],
      record.requiredRoots == ["create_tweet"], record.bodyFields == ["queryId"],
      (try? record.variables()) == [
        "broadcast": .bool(true), "disallowed_reply_options": .null,
        "media": .object(["media_entities": .array([]), "possibly_sensitive": .bool(false)]),
        "semantic_annotation_options": .object(["source": .string("Profile")]),
      ],
      let base = try? ReviewedPublishingCatalog.profile(record, browser: browser)
    else { return nil }
    return PublishingRequestProfile(
      endpoint: base.endpoint, bearer: base.bearer, transactionIDs: base.transactionIDs,
      requestHeaders: base.requestHeaders,
      payload: { values in
        guard Set(values.keys) == ["tweet_text", "semantic_annotation_ids"],
          let text = values["tweet_text"]?.stringValue,
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          PostLength.remaining(text) >= 0,
          let annotations = values["semantic_annotation_ids"]?.arrayValue, annotations.count == 1,
          let annotation = annotations.first?.objectValue,
          Set(annotation.keys) == ["group_id", "domain_id", "entity_id"],
          annotation["group_id"] == .string("8"), annotation["domain_id"] == .string("31"),
          let id = annotation["entity_id"]?.stringValue, !id.isEmpty, id.utf8.count <= 1024
        else { throw PublishingError.unavailable }
        return try base.payload(values)
      })
  }
}

/// Candidate request validation is testable while the live catalog remains closed.
/// This cannot construct an endpoint or authorize a transport.
enum CommunityMediaRequest {
  static func validate(_ values: [String: JSONValue], mediaCount: Int) throws {
    guard (2...4).contains(mediaCount),
      Set(values.keys) == ["tweet_text", "media", "semantic_annotation_ids"],
      let text = values["tweet_text"]?.stringValue,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PostLength.remaining(text) >= 0,
      let media = values["media"]?.objectValue,
      Set(media.keys) == ["media_entities", "possibly_sensitive"],
      media["possibly_sensitive"] == .bool(false),
      let entities = media["media_entities"]?.arrayValue, entities.count == mediaCount,
      entities.allSatisfy({
        Set($0.objectValue?.keys.map { $0 } ?? []) == ["media_id", "tagged_users"]
          && $0.at(["tagged_users"]) == .array([])
          && $0.at(["media_id"])?.stringValue.map({ !$0.isEmpty && $0.utf8.count <= 1024 })
            == true
      }),
      Set(entities.compactMap { $0.at(["media_id"])?.stringValue }).count == mediaCount,
      let annotations = values["semantic_annotation_ids"]?.arrayValue, annotations.count == 1,
      let annotation = annotations.first?.objectValue,
      Set(annotation.keys) == ["group_id", "domain_id", "entity_id"],
      annotation["group_id"] == .string("8"), annotation["domain_id"] == .string("31"),
      let id = annotation["entity_id"]?.stringValue, !id.isEmpty, id.utf8.count <= 1024
    else { throw CommunityPostingError.unavailable }
  }
}

/// One membership read before media uploads, then a single create confirmed by the post X
/// returns. There is no challenge replay or inferred posting-permission field.
struct LiveCommunityPublisher: Sendable {
  let sender: LiveRequestSender
  let configured: Bool

  var communityPublishingAvailable: Bool {
    configured && ReviewedCommunityPublishingCatalog.enabled
      && sender.webClient != nil && sender.transactions != nil
  }
  var communityMediaPublishingAvailable: Bool {
    configured && ReviewedCommunityPublishingCatalog.photoVideoEnabled
      && sender.webClient != nil && sender.transactions != nil
  }

  func validatePhotoVideoCommunityPublishing(
    target: CommunityDraftTarget, mediaCount: Int, owner: AccountRef
  ) async throws {
    guard communityMediaPublishingAvailable, target.isValid, (2...4).contains(mediaCount)
    else { throw CommunityPostingError.unavailable }
    let fresh = try await readCommunity(target.id, owner: owner)
    guard fresh.owner == owner, fresh.community.id == target.id,
      fresh.membershipIsConfirmed, fresh.community.membershipStatus == .member
    else { throw CommunityPostingError.membershipChanged }
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = ReviewedCommunityPublishingCatalog().createPhotoVideo(
        browser: browser, mediaCount: mediaCount),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw CommunityPostingError.unavailable }
  }

  func createPhotoVideoCommunityPost(
    text: String, target: CommunityDraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void
  ) async throws -> PostIdentity {
    try await createPhotoVideoCommunityPost(
      text: text, target: target, media: media, owner: owner, beforeSend: beforeSend,
      onDispatched: nil)
  }

  func createPhotoVideoCommunityPost(
    text: String, target: CommunityDraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    // Membership was read by the preflight that ran before the uploads.
    guard communityMediaPublishingAvailable, target.isValid, MixedMediaIntent.supported(media),
      (2...4).contains(media.count)
    else { throw CommunityPostingError.unavailable }
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = ReviewedCommunityPublishingCatalog().createPhotoVideo(
        browser: browser, mediaCount: media.count),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw CommunityPostingError.unavailable }
    let payload = try profile.payload([
      "tweet_text": .string(text),
      "media": .object([
        "media_entities": .array(
          media.map {
            .object(["media_id": .string($0.id), "tagged_users": .array([])])
          }), "possibly_sensitive": .bool(false),
      ]),
      "semantic_annotation_ids": .array([
        .object([
          "group_id": .string("8"), "domain_id": .string("31"), "entity_id": .string(target.id),
        ])
      ]),
    ])
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, scope: .background, challengePolicy: .stopWithoutReplay,
      beforeSend: beforeSend,
      wasDispatched: onDispatched,
      record: {
        record(profile.endpoint, kind: "community-mixed-create-ack", failure: $0, status: $1)
      },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.serviceErrors.isEmpty, let data = envelope.data else {
          throw PublishingError.rejected
        }
        return try CommunityPostIntent.acknowledgement(data)
      })
  }

  func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext {
    let query = EntityLookup.communityHeader(id).queryIdentity(account: owner.id)
    guard configured, !id.isEmpty, id.utf8.count <= 1024,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb015Web1), browser: browser,
        shape: .communityHeader, maximumRedirectHops: 0, maximumAttempts: 1,
        values: { request in
          guard request.query == query, request.direction == .refresh else {
            throw CommunityPostingError.unavailable
          }
          return ["communityId": .string(id)]
        }),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw CommunityPostingError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { record(profile.endpoint, kind: "community-header", failure: $0, status: $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.serviceErrors.isEmpty, let data = envelope.data else {
          throw CommunityPostingError.unavailable
        }
        return CommunityPostingContext(
          owner: owner,
          community: try CommunityPostingProtocol.community(
            data, requestedID: id, owner: owner.id),
          membershipIsConfirmed: CommunityPostingProtocol.membershipIsConfirmed(data))
      })
  }

  func createCommunityPost(
    text: String, target: CommunityDraftTarget, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void
  ) async throws -> PostIdentity {
    try await createCommunityPost(
      text: text, target: target, owner: owner, beforeSend: beforeSend, onDispatched: nil)
  }

  func createCommunityPost(
    text: String, target: CommunityDraftTarget, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    // The composer read the community; X refuses a create from a non-member.
    guard communityPublishingAvailable, target.isValid else {
      throw CommunityPostingError.unavailable
    }
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = ReviewedCommunityPublishingCatalog().create(browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw CommunityPostingError.unavailable }
    let payload = try profile.payload([
      "tweet_text": .string(text),
      "semantic_annotation_ids": .array([
        .object([
          "group_id": .string("8"), "domain_id": .string("31"), "entity_id": .string(target.id),
        ])
      ]),
    ])
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, scope: .background, challengePolicy: .stopWithoutReplay,
      beforeSend: beforeSend,
      wasDispatched: onDispatched,
      record: { record(profile.endpoint, kind: "community-create-ack", failure: $0, status: $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.serviceErrors.isEmpty, let data = envelope.data else {
          throw PublishingError.rejected
        }
        return try CommunityPostIntent.acknowledgement(data)
      })
  }

  private func record(
    _ endpoint: PipelineEndpoint, kind: String, failure: (any Error)?, status: Int?
  ) {
    sender.recordPublishing(
      contractID: endpoint.key.contractID, kind: kind, failure: failure, status: status)
  }
}
