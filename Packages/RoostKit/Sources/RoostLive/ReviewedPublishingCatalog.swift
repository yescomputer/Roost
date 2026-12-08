import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking

/// A reviewed description of creating a post (XGQL-317) or deleting one (XGQL-324).
public struct PublishingRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let requestHeaders: [String: String]
  /// The body for the caller's declared variables; any other variable is refused.
  public let payload: @Sendable (_ values: [String: JSONValue]) throws -> GraphQLPayload
}

/// Creating and deleting posts as `Contracts/reviewed.json` describes them (observed
/// 2026-09-28). Whether a request may be sent is still decided by the pipeline's gate. Text and
/// image polls have their own records; neither falls back to a plain post.
public struct ReviewedPublishingCatalog: Sendable {
  public init() {}

  public func create(browser: BrowserProfile, version: Int = 1) -> PublishingRequestProfile? {
    let id: EndpointID = version == 12 ? .xgql317Web12 : .xgql317Web1
    return try? Self.profile(EndpointRegistry.bundled.reviewed(id), browser: browser)
  }

  public func createPoll(browser: BrowserProfile) -> PublishingRequestProfile? {
    try? Self.profile(EndpointRegistry.bundled.reviewed(.xgql317Web2), browser: browser)
  }

  public func createChoiceImagePoll(browser: BrowserProfile) -> PublishingRequestProfile? {
    try? Self.profile(EndpointRegistry.bundled.reviewed(.xgql317Web3), browser: browser)
  }

  public func createPhotoVideo(browser: BrowserProfile, mediaCount: Int = 2)
    -> PublishingRequestProfile?
  {
    let id: EndpointID
    switch mediaCount {
    case 2: id = .xgql317Web4
    case 3...4: id = .xgql317Web6
    default: return nil
    }
    return try? Self.profile(EndpointRegistry.bundled.reviewed(id), browser: browser)
  }

  public func createPhotoVideo(
    browser: BrowserProfile, target: DraftTarget, mediaCount: Int
  ) -> PublishingRequestProfile? {
    guard (2...4).contains(mediaCount) else { return nil }
    let id: EndpointID
    switch target {
    case .newPost: return createPhotoVideo(browser: browser, mediaCount: mediaCount)
    case .quote(let post) where !post.postID.isEmpty: id = .xgql317Web7
    case .reply(let post) where !post.postID.isEmpty: id = .xgql317Web8
    default: return nil
    }
    return try? Self.profile(EndpointRegistry.bundled.reviewed(id), browser: browser)
  }

  public func delete(browser: BrowserProfile) -> PublishingRequestProfile? {
    try? Self.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == "XGQL-324" && $0.channel == .web && $0.method == "POST"
      }, browser: browser)
  }

  public func createPhotoVideoThread(
    browser: BrowserProfile, target: DraftTarget, mediaCount: Int
  ) -> PublishingRequestProfile? {
    guard (2...4).contains(mediaCount) else { return nil }
    let id: EndpointID
    switch target {
    case .newPost: id = .xgql317Web9
    case .reply(let post) where !post.postID.isEmpty: id = .xgql317Web10
    default: return nil
    }
    return try? Self.profile(EndpointRegistry.bundled.reviewed(id), browser: browser)
  }

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> PublishingRequestProfile?
  {
    guard let record, record.response == .json, record.operationID != nil,
      record.method == "POST", record.encoding == .postObject, let url = record.baseURL
    else { return nil }
    return PublishingRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: true, maximumBytes: 2 * 1024 * 1024,
        timeout: "web-graphql-write"),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      requestHeaders: record.contentTypeHeader,
      payload: { values in try record.graphQLPayload(adding: values) })
  }
}
