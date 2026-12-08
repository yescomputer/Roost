import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// The observed profile for a GIF the server pulls from a provider address: INIT only.
public struct ReviewedSourceGIFUploadCatalog: MediaUploadRequestCatalog {
  public init() {}
  public func upload(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xMedia01Web10), browser: browser)
  }
  public func status(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xMedia01Web3), browser: browser)
  }
}

/// X-MEDIA-01 for a GIF chosen in X's own picker. INIT names the provider address and the
/// server fetches it; the client then reads STATUS until the media is ready. There is no
/// APPEND or FINALIZE, so a missing or unfinished media is never sent to CreateTweet.
public struct LiveSourceGifUploads: RemoteGifUploading {
  /// Bounded polling: the observation answered in_progress once and then succeeded.
  static let maximumStatusReads = 8
  static let maximumWaitSeconds = 5

  private let sender: LiveRequestSender
  private let catalog: (any MediaUploadRequestCatalog)?
  private let challenges: ChallengeCoordinator

  public init(context: LiveRequestContext, catalog: (any MediaUploadRequestCatalog)?) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  public func validateSourceGif(owner: AccountRef) async throws {
    _ = try await configured(owner)
  }

  public func uploadSourceGif(_ gif: DraftRemoteGif, owner: AccountRef) async throws -> String {
    guard GifMediaURL.parse(gif.sourceURL.absoluteString) == gif.sourceURL else {
      throw PublishingError.unavailable
    }
    let (upload, status) = try await configured(owner)
    let initialized = try await send(
      upload,
      values: [
        "media_category": "tweet_gif", "media_type": "image/gif",
        "source_url": gif.sourceURL.absoluteString,
      ], command: "INIT", owner: owner
    ) { data in
      guard let id = data?.at(["media_id_string"])?.stringValue, !id.isEmpty, id.count <= 64
      else { throw PublishingError.rejected }
      return id
    }
    guard sender.permits(status.endpoint, bearer: status.bearer) else {
      // The media exists but its readiness cannot be read; never create with it.
      throw PublishingError.rejected
    }
    var delay = 1
    for _ in 0..<Self.maximumStatusReads {
      let state = try await send(
        status, values: ["media_id": initialized], command: "STATUS", owner: owner
      ) { data in
        guard let data, data.at(["media_id_string"])?.stringValue == initialized else {
          throw PublishingError.rejected
        }
        return try LiveMediaUploadCommands.processing(data, required: true)
      }
      switch state {
      case .succeeded: return initialized
      case .failed: throw PublishingError.rejected
      case .pending(let hint, _), .inProgress(let hint, _):
        delay = min(max(hint ?? delay, 1), Self.maximumWaitSeconds)
        try await Task.sleep(for: .seconds(delay))
        delay = min(delay * 2, Self.maximumWaitSeconds)
      }
    }
    throw PublishingError.rejected
  }

  private func configured(_ owner: AccountRef) async throws -> (
    MediaUploadRequestProfile, MediaUploadRequestProfile
  ) {
    guard let catalog, let browser = await sender.service.browserProfile(for: owner),
      let upload = catalog.upload(browser: browser), upload.endpoint.method == "POST",
      let status = catalog.status(browser: browser), status.endpoint.method == "GET",
      sender.permits(
        upload.endpoint, bearer: upload.bearer, transactionIDs: false),
      sender.permits(
        status.endpoint, bearer: status.bearer, transactionIDs: false)
    else { throw PublishingError.unavailable }
    return (upload, status)
  }

  private func send<Value: Sendable>(
    _ profile: MediaUploadRequestProfile, values: [String: String], command: String,
    owner: AccountRef, confirm: @escaping @Sendable (JSONValue?) throws -> Value
  ) async throws -> Value {
    guard let browser = await sender.service.browserProfile(for: owner) else {
      throw PublishingError.unavailable
    }
    let endpoint = profile.endpoint
    let address = try profile.address(values.merging(["command": command]) { $1 })
    return try await sender.send(
      endpoint, bearer: profile.bearer, owner: owner, browser: browser, scope: .background,
      challengePolicy: .stopWithoutReplay,
      record: { failure, httpStatus in
        sender.recordMediaUpload(
          contractID: endpoint.key.contractID, command: command, failure: failure,
          status: httpStatus)
      },
      build: {
        var request = URLRequest(url: address)
        request.httpMethod = endpoint.method
        return request
      },
      decode: { try confirm($0.data) })
  }
}
