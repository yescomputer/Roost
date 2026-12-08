public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct PhotoMetadataProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let body: @Sendable (String, String?, [MediaSensitiveWarning]) throws -> Data
}

/// The observed GIF metadata body: the ALT the person kept and the provider origin the picker
/// chose. It fixes no download flag and no warning.
public struct GifMetadataProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let body: @Sendable (String, String, String, String?) throws -> Data
}

public struct ReviewedPhotoMetadataCatalog: Sendable {
  public init() {}

  public func profile(browser: BrowserProfile) -> PhotoMetadataProfile? {
    // web.2 is the profile that declares the observed content-warning field; the earlier
    // web.1 description-only record stays as a historical observation.
    try? Self.profile(
      EndpointRegistry.bundled.reviewed(.xMedia02Web2),
      browser: browser)
  }

  /// The GIF profile observed on 2026-10-20: a provider origin and no download companion.
  public func gifProfile(browser: BrowserProfile) -> GifMetadataProfile? {
    try? Self.gifProfile(
      EndpointRegistry.bundled.reviewed(.xMedia02Web3), browser: browser)
  }

  static func gifProfile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> GifMetadataProfile?
  {
    guard let record, record.response == .empty, record.method == "POST",
      record.encoding == .postObject, record.requiredRoots.isEmpty, let url = record.baseURL
    else { return nil }
    return GifMetadataProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: false, maximumBytes: 256 * 1024,
        timeout: "web-photo-description", response: .empty),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      body: { mediaID, originID, provider, text in
        var added: [String: JSONValue] = [
          "media_id": .string(mediaID),
          "found_media_origin": .object([
            "id": .string(originID), "provider": .string(provider),
          ]),
        ]
        if let text, !text.isEmpty { added["alt_text"] = .object(["text": .string(text)]) }
        let values = try record.variables(adding: added)
        return try JSONEncoder().encode(JSONValue.object(values))
      })
  }

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> PhotoMetadataProfile?
  {
    guard let record, record.response == .empty, record.method == "POST",
      record.encoding == .postObject, record.requiredRoots.isEmpty, let url = record.baseURL
    else { return nil }
    return PhotoMetadataProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: false, maximumBytes: 256 * 1024,
        timeout: "web-photo-description", response: .empty),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      body: { mediaID, text, warning in
        var added: [String: JSONValue] = ["media_id": .string(mediaID)]
        if let text { added["alt_text"] = .object(["text": .string(text)]) }
        if !warning.isEmpty {
          added["sensitive_media_warning"] = .array(warning.map { .string($0.rawValue) })
        }
        guard added.count > 1 else { throw PublishingError.unavailable }
        let values = try record.variables(adding: added)
        return try JSONEncoder().encode(JSONValue.object(values))
      })
  }
}

/// A photo description or content warning is sent only after upload, and confirmed before
/// creating its post. Empty HTTP 200 is the observed success; HTML, arbitrary JSON and other
/// 2xx never confirm it. The observed body keeps the companion allow_download_status.
public struct LivePhotoMetadata: PhotoMetadataWriting {
  private let sender: LiveRequestSender
  private let catalog: ReviewedPhotoMetadataCatalog?
  private let challenges: ChallengeCoordinator

  public init(
    context: LiveRequestContext,
    catalog: ReviewedPhotoMetadataCatalog?
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  public func setAltText(_ text: String, mediaID: String, owner: AccountRef) async throws {
    try await setMetadata(altText: text, warning: [], mediaID: mediaID, owner: owner)
  }

  /// A GIF chosen from X's picker keeps the provider origin X returned; the ALT stays optional.
  public func setGifMetadata(
    altText: String?, origin: UploadedGifOrigin, mediaID: String, owner: AccountRef
  ) async throws {
    let normalized = altText.flatMap { PhotoAltText.normalized($0) }
    guard !mediaID.isEmpty, !origin.assetID.isEmpty,
      altText == nil || (normalized != nil && PhotoAltText.remaining(altText ?? "") >= 0),
      let catalog, let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.gifProfile(browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    let endpoint = profile.endpoint
    let body = try profile.body(
      mediaID, origin.assetID, origin.provider.rawValue, normalized)
    let sender = sender
    try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser, scope: .background, challengePolicy: .stopWithoutReplay,
      record: { record(endpoint, failure: $0, status: $1) },
      build: { .post(endpoint.baseURL, body: body, contentType: "application/json") },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.data == nil,
          envelope.body.isEmpty, envelope.error.serviceErrors.isEmpty
        else { throw PublishingError.rejected }
        sender.observeResponse(
          endpoint.key.contractID,
          .object([
            "httpStatus": .integer(200), "bodyBytes": .integer(0),
          ]))
      })
  }

  public func setMetadata(
    altText: String?, warning: [MediaSensitiveWarning], mediaID: String, owner: AccountRef
  ) async throws {
    let normalized = altText.flatMap { PhotoAltText.normalized($0) }
    let warning = MediaSensitiveWarning.ordered(warning)
    guard !mediaID.isEmpty,
      normalized != nil || !warning.isEmpty,
      altText == nil || (normalized != nil && PhotoAltText.remaining(altText ?? "") >= 0),
      warning.count <= MediaSensitiveWarning.allCases.count,
      let catalog, let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.profile(browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    let endpoint = profile.endpoint
    let body = try profile.body(mediaID, normalized, warning)
    let sender = sender
    // ALT belongs to the publish job, while its captured session must still be the same.
    try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser, scope: .background, challengePolicy: .stopWithoutReplay,
      record: { record(endpoint, failure: $0, status: $1) },
      build: { .post(endpoint.baseURL, body: body, contentType: "application/json") },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.data == nil,
          envelope.body.isEmpty, envelope.error.serviceErrors.isEmpty
        else { throw PublishingError.rejected }
        // Value-free observation of an empty response, not a fabricated service payload.
        sender.observeResponse(
          endpoint.key.contractID,
          .object([
            "httpStatus": .integer(200), "bodyBytes": .integer(0),
          ]))
      })
  }

  private func record(_ endpoint: PipelineEndpoint, failure: (any Error)?, status: Int?) {
    sender.recordPublishing(
      contractID: endpoint.key.contractID, kind: "photo-alt", failure: failure, status: status)
  }
}
