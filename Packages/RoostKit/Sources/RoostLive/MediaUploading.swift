import CryptoKit
public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostMedia
public import RoostNetworking
import RoostPlatform

/// A reviewed description of X-MEDIA-01: one address for every step, the step's parameters in
/// the query, and for APPEND a multipart body.
public struct MediaUploadRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let requiresProcessing: Bool
  public let includesOriginalMD5: Bool
  public let usesAppendMulti: Bool
  public let includesMediaCategory: Bool
  var maximumAppendSourceBytes: Int {
    if usesAppendMulti { return VideoUploadPreparation.publishingSegmentBytes }
    if endpoint.key.contractID == "X-MEDIA-01", [7, 8, 9].contains(endpoint.key.profileVersion) {
      return ChoiceImageUploadPreparation.maximumPreparedBytes
    }
    return 4 * 1024 * 1024
  }
  /// The address with the step's parameters; any value outside the review is refused.
  public let address: @Sendable (_ values: [String: String]) throws -> URL
}

public protocol MediaUploadRequestCatalog: Sendable {
  func upload(browser: BrowserProfile) -> MediaUploadRequestProfile?
  func status(browser: BrowserProfile) -> MediaUploadRequestProfile?
}

extension MediaUploadRequestCatalog {
  public nonisolated func status(browser: BrowserProfile) -> MediaUploadRequestProfile? { nil }
}

/// Uploads as `Contracts/reviewed.json` describes them (observed 2026-09-29): photos for posts.
public struct ReviewedMediaUploadCatalog: MediaUploadRequestCatalog {
  public init() {}

  public func upload(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? Self.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == "X-MEDIA-01" && $0.channel == .web && $0.encoding == .mediaUpload
      }, browser: browser)
  }

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> MediaUploadRequestProfile?
  {
    guard let record, record.response == .json, ["POST", "GET"].contains(record.method),
      record.operationID == nil, let url = record.baseURL
    else { return nil }
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: record.method == "GET" ? .read : .write,
      idempotent: record.method == "GET", graphQL: false, requiredRoots: [],
      maximumBytes: 1024 * 1024,
      timeout: TimeoutProfile(name: "web-media-upload", idleSeconds: 60, overall: .seconds(180)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: record.headers),
      redirects: RedirectPolicy(maximumHops: 0, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1),
      challenge: .cloudflare)
    return MediaUploadRequestProfile(
      endpoint: endpoint, bearer: record.bearer == .webClient ? .webClient : .none,
      requiresProcessing: record.requestValues["media_category"] == ["tweet_gif"]
        || record.requestValues["media_category"] == ["amplify_video"]
        || record.method == "GET",
      includesOriginalMD5: record.requestVariables.contains("original_md5"),
      usesAppendMulti: record.requestValues["command"]?.contains("APPENDMULTI") == true,
      includesMediaCategory: record.requestVariables.contains("media_category"),
      address: { values in
        let checked = try record.variables(adding: values.mapValues { .string($0) })
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        // The step first, then the other parameters by name.
        components?.queryItems = checked.keys.sorted { lhs, rhs in
          lhs == "command" || (rhs != "command" && lhs < rhs)
        }.compactMap { name in
          checked[name]?.stringValue.map { URLQueryItem(name: name, value: $0) }
        }
        guard let address = components?.url else { throw PublishingError.unavailable }
        return address
      })
  }
}

/// Independently reviewed GIF POST steps and processing reads. Photos retain profile 1.
public struct ReviewedGIFUploadCatalog: MediaUploadRequestCatalog {
  public init() {}
  public func upload(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xMedia01Web2), browser: browser)
  }
  public func status(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xMedia01Web3), browser: browser)
  }
}

/// The observed MP4 form, including bounded 8 MiB segments and per-segment MD5.
public struct ReviewedVideoUploadCatalog: MediaUploadRequestCatalog {
  public init() {}
  public func upload(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xMedia01Web6), browser: browser)
  }
  public func status(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xMedia01Web3), browser: browser)
  }
}

/// Independently observed PNG card-image upload; never uses ordinary tweet-image defaults.
public struct ReviewedChoiceImageUploadCatalog: MediaUploadRequestCatalog {
  public init() {}
  public func upload(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(.xMedia01Web7), browser: browser)
  }
}

/// X-MEDIA-01 through the account's request context, each step sent once. INIT counts only with
/// a media ID, APPEND only with a 2xx answer, FINALIZE and STATUS only when they name the same
/// media. Animated media requires an explicit processing state; photos need no STATUS.
public struct LiveMediaUploadCommands: MediaUploadCommands {
  private let sender: LiveRequestSender
  private let catalog: (any MediaUploadRequestCatalog)?
  private let challenges: ChallengeCoordinator

  /// Without a catalog no step can be sent (local test accounts never reach X).
  public init(
    context: LiveRequestContext,
    catalog: (any MediaUploadRequestCatalog)?
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  public func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.upload(browser: browser), !profile.usesAppendMulti
    else { throw PublishingError.unavailable }
    var values = ["total_bytes": String(totalBytes), "media_type": mediaType]
    if profile.includesMediaCategory {
      values["media_category"] = category
    } else if !category.isEmpty {
      throw PublishingError.rejected
    }
    return try await send(
      "INIT", values: values, owner: owner
    ) { data in
      guard let id = data?.at(["media_id_string"])?.stringValue, !id.isEmpty else {
        throw PublishingError.rejected
      }
      return id
    }
  }

  public func initialize(source: MediaUploadSource, owner: AccountRef) async throws -> String {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.upload(browser: browser)
    else { throw PublishingError.unavailable }
    guard profile.usesAppendMulti else {
      return try await initialize(
        totalBytes: source.totalBytes, mediaType: source.mediaType,
        category: source.category, owner: owner)
    }
    let duration = try Self.validateVideo(source)
    return try await send(
      "INIT",
      values: [
        "total_bytes": String(source.totalBytes), "media_type": source.mediaType,
        "media_category": source.category,
        "video_duration_ms": String(duration),
      ], owner: owner
    ) { data in
      guard let id = data?.at(["media_id_string"])?.stringValue, !id.isEmpty else {
        throw PublishingError.rejected
      }
      return id
    }
  }

  public func append(
    mediaID: String, segmentIndex: Int, segment: URL, source: MediaUploadSource,
    owner: AccountRef, progress: (@Sendable (Int) -> Void)? = nil
  ) async throws {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.upload(browser: browser)
    else { throw PublishingError.unavailable }
    guard profile.usesAppendMulti else {
      return try await append(
        mediaID: mediaID, segmentIndex: segmentIndex, segment: segment,
        owner: owner, progress: progress)
    }
    _ = try Self.validateVideo(source)
    let segmentCount = (source.totalBytes - 1) / source.segmentBytes + 1
    guard segmentIndex >= 0, segmentIndex < segmentCount else {
      throw PublishingError.rejected
    }
    let length = min(source.segmentBytes, source.totalBytes - segmentIndex * source.segmentBytes)
    guard try segment.resourceValues(forKeys: [.fileSizeKey]).fileSize == length
    else { throw PublishingError.rejected }
    let md5 = try Self.segmentMD5(segment, expectedBytes: length)
    try await appendBody(
      "APPENDMULTI",
      values: [
        "media_id": mediaID, "max_segment_size": String(length),
        "media_md5": md5, "segment_indexes": String(segmentIndex),
      ], segment: segment, owner: owner, maximumSourceBytes: profile.maximumAppendSourceBytes,
      progress: progress)
  }

  private static func validateVideo(_ source: MediaUploadSource) throws -> Int {
    guard source.mediaType == "video/mp4", source.category == "amplify_video",
      source.totalBytes > 0, source.totalBytes <= VideoUploadPreparation.publishingMaximumBytes,
      source.segmentBytes == min(source.totalBytes, VideoUploadPreparation.publishingSegmentBytes),
      let duration = source.durationMilliseconds,
      duration > 0,
      duration <= Int(VideoUploadPreparation.publishingMaximumDurationSeconds * 1000),
      source.originalMD5.utf8.count == 32,
      source.originalMD5.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw PublishingError.rejected }
    return duration
  }

  private static func segmentMD5(_ file: URL, expectedBytes: Int) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var digest = Insecure.MD5()
    var remaining = expectedBytes
    while remaining > 0 {
      try Task.checkCancellation()
      guard let bytes = try handle.read(upToCount: min(remaining, 64 * 1024)), !bytes.isEmpty else {
        throw PublishingError.rejected
      }
      digest.update(data: bytes)
      remaining -= bytes.count
    }
    guard try handle.read(upToCount: 1)?.isEmpty != false else { throw PublishingError.rejected }
    return digest.finalize().lowercaseHex
  }

  @concurrent
  public func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  )
    async throws
  {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.upload(browser: browser), !profile.usesAppendMulti
    else { throw PublishingError.unavailable }
    try await appendBody(
      "APPEND", values: ["media_id": mediaID, "segment_index": String(segmentIndex)],
      segment: segment, owner: owner, maximumSourceBytes: profile.maximumAppendSourceBytes,
      progress: progress)
  }

  @concurrent
  private func appendBody(
    _ command: String, values: [String: String], segment: URL, owner: AccountRef,
    maximumSourceBytes: Int, progress: (@Sendable (Int) -> Void)?
  )
    async throws
  {
    let boundary =
      "----WebKitFormBoundary"
      + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
    let body = try MultipartFileBody.prepare(
      source: segment, directory: segment.deletingLastPathComponent(), name: "media",
      filename: "blob", contentType: "application/octet-stream", boundary: boundary,
      maximumSourceBytes: maximumSourceBytes)
    defer { try? FileManager.default.removeItem(at: body.file) }
    try await send(
      command, values: values,
      body: (body.file, body.contentType), owner: owner,
      progress: { progress?(body.payloadBytesSent(bodyBytes: $0)) }, confirm: { _ in () })
  }

  public func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.upload(browser: browser)
    else { throw PublishingError.unavailable }
    var values = ["media_id": mediaID]
    if profile.includesOriginalMD5 { values["original_md5"] = originalMD5 }
    if profile.usesAppendMulti { values["allow_async"] = "true" }
    let required = profile.requiresProcessing
    return try await send(
      "FINALIZE", values: values, owner: owner
    ) { data in
      guard let data, data.at(["media_id_string"])?.stringValue == mediaID else {
        throw PublishingError.rejected
      }
      return try Self.processing(data, required: required)
    }
  }

  public func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    try await send("STATUS", values: ["media_id": mediaID], owner: owner) { data in
      guard let data, data.at(["media_id_string"])?.stringValue == mediaID else {
        throw PublishingError.rejected
      }
      return try Self.processing(data, required: true)
    }
  }

  /// Only the photo profile accepts absent `processing_info` as ready.
  static func processing(_ data: JSONValue, required: Bool = false) throws -> ProcessingState {
    guard data.objectValue != nil else { throw PublishingError.rejected }
    if let error = data.at(["error"]), error != .null { throw PublishingError.rejected }
    if let errors = data.at(["errors"]), errors != .null, errors.arrayValue?.isEmpty != true {
      throw PublishingError.rejected
    }
    guard let info = data.at(["processing_info"]) else {
      guard !required else { throw PublishingError.rejected }
      return .succeeded
    }
    guard info.objectValue != nil else { throw PublishingError.rejected }
    func integer(_ name: String, range: ClosedRange<Int>) throws -> Int? {
      guard let value = info.at([name]) else { return nil }
      guard let raw = value.integerValue, let result = Int(exactly: raw), range.contains(result)
      else { throw PublishingError.rejected }
      return result
    }
    let hint = try integer("check_after_secs", range: 0...Int.max)
    let percent = try integer("progress_percent", range: 0...100)
    if info.at(["state"])?.stringValue != "failed",
      let error = info.at(["error"]), error != .null
    {
      throw PublishingError.rejected
    }
    switch info.at(["state"])?.stringValue {
    case "succeeded": return .succeeded
    case "pending": return .pending(checkAfterSeconds: hint, progressPercent: percent)
    case "in_progress": return .inProgress(checkAfterSeconds: hint, progressPercent: percent)
    case "failed": return .failed
    default: throw PublishingError.rejected
    }
  }

  private func send<Value: Sendable>(
    _ command: String, values: [String: String], body: (URL, String)? = nil, owner: AccountRef,
    progress: (@Sendable (Int64) -> Void)? = nil,
    confirm: @escaping @Sendable (JSONValue?) throws -> Value
  ) async throws -> Value {
    guard let catalog, let browser = await sender.service.browserProfile(for: owner),
      let profile = command == "STATUS"
        ? catalog.status(browser: browser) : catalog.upload(browser: browser),
      sender.permits(profile.endpoint, bearer: profile.bearer)
    else { throw PublishingError.unavailable }
    let endpoint = profile.endpoint
    let address = try profile.address(values.merging(["command": command]) { $1 })
    // A process-owned upload outlives its page, but cannot adopt a replacement session.
    return try await sender.send(
      endpoint, bearer: profile.bearer, owner: owner, browser: browser, scope: .background,
      bodyFile: body?.0, uploadProgress: progress, challengePolicy: .stopWithoutReplay,
      record: { record(command, endpoint: endpoint, failure: $0, status: $1) },
      build: {
        var request = URLRequest(url: address)
        request.httpMethod = endpoint.method
        if let (_, type) = body {
          request.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        return request
      },
      decode: { try confirm($0.data) })
  }

  private func record(
    _ command: String, endpoint: PipelineEndpoint, failure: (any Error)?, status: Int?
  ) {
    sender.recordMediaUpload(
      contractID: endpoint.key.contractID, command: command, failure: failure, status: status)
  }
}

/// Official profile PNG upload omits media_category. It never inherits tweet/card categories.
public struct ReviewedProfileImageUploadCatalog: MediaUploadRequestCatalog {
  private let slot: ProfileImageSlot
  public init(slot: ProfileImageSlot = .avatar) { self.slot = slot }
  public func upload(browser: BrowserProfile) -> MediaUploadRequestProfile? {
    try? ReviewedMediaUploadCatalog.profile(
      EndpointRegistry.bundled.reviewed(slot == .avatar ? .xMedia01Web8 : .xMedia01Web9),
      browser: browser)
  }
}
