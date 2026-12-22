public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostText
import Synchronization

/// A reviewed description of X-REST-32: the endpoint, the fixed body fields and the per-request
/// fields the observation proved, and whether it needs transaction IDs.
public struct TranslationRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let contentType: String
  /// The JSON text body for one post and target language; only declared fields are added.
  public let body: @Sendable (_ postID: String, _ target: String) throws -> Data
}

/// X's translation as `Contracts/reviewed.json` describes it (X-REST-32.web.1). Whether the
/// request may be sent is still decided by the pipeline's gate.
public struct ReviewedTranslationCatalog: Sendable {
  public init() {}

  /// The account's own browser profile shapes the request headers.
  public func translation(browser: BrowserProfile) -> TranslationRequestProfile? {
    try? Self.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == XPostTranslation.contractID && $0.channel == .web
          && $0.encoding == .postText
      }, browser: browser)
  }

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> TranslationRequestProfile?
  {
    guard let record, record.response == .jsonLines, record.method == "POST",
      record.operationID == nil, let url = record.baseURL
    else { return nil }
    var extras = record.headers
    guard let contentType = extras.removeValue(forKey: "content-type") else { return nil }
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: .read, idempotent: true, graphQL: false, requiredRoots: [],
      maximumBytes: 1024 * 1024,
      timeout: TimeoutProfile(name: "web-translation", idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: extras),
      redirects: RedirectPolicy(maximumHops: 2, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 2),
      challenge: .cloudflare, response: .jsonLines)
    return TranslationRequestProfile(
      endpoint: endpoint, bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required, contentType: contentType,
      body: { postID, target in
        let fields = try record.variables(adding: [
          "id": .string(postID), "dst_lang": .string(target),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONValue.object(fields))
      })
  }
}

/// Both X services use the reviewed pipeline, the active account and separate budgets.
public struct LivePostTranslator: PostTranslating {
  private let sender: LiveRequestSender
  private let catalog: ReviewedTranslationCatalog?
  package var quota = XTranslationQuota()

  /// `report` receives a value-free record of every attempt; the context's response observer
  /// (Debug probes only) receives each raw answer to make redacted fixtures from.
  public init(
    context: LiveRequestContext,
    catalog: ReviewedTranslationCatalog?
  ) {
    sender = context.sender
    self.catalog = catalog
  }

  public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    guard let catalog, Translation.isX(request.providerKey), request.sourceText == nil,
      let browser = await sender.service.browserProfile(for: request.owner)
    else { throw .unavailable }
    try await quota.acquire(request)
    let observation = Mutex<XTranslationObservation?>(nil)
    let observe: @Sendable (NetworkResponse) -> Void = { response in
      let sample = Self.observation(response)
      observation.withLock { $0 = sample }
    }
    let value: Translation
    do {
      try Task.checkCancellation()
      if request.providerKey == Translation.stratoProvider {
        value = try await strato(request, browser: browser, observe: observe)
      } else if let profile = catalog.translation(browser: browser),
        sender.permits(
          profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
      {
        value = try await send(request, profile: profile, browser: browser, observe: observe)
      } else {
        throw PostTranslationError.unavailable
      }
    } catch {
      let sample = observation.withLock { $0 }
      let until = await quota.release(request, budget: sample)
      if let until { throw .cooldown(until: until) }
      throw (error as? PostTranslationError) ?? .failed
    }
    let sample = observation.withLock { $0 }
    let until = await quota.release(request, budget: sample)
    if sample?.limited == true, let until { throw .cooldown(until: until) }
    return value
  }

  static func observation(_ response: NetworkResponse) -> XTranslationObservation {
    let headers = response.headers
    let now = response.responseReceivedAt ?? Date()
    let reset = headers["x-rate-limit-reset"].flatMap(Int64.init).map {
      Date(timeIntervalSince1970: Double($0))
    }
    let retry = ServerBackoff.delay(headers["retry-after"], receivedAt: now).map {
      now.addingTimeInterval(Double($0.components.seconds))
    }
    return XTranslationObservation(
      limit: headers["x-rate-limit-limit"].flatMap(Int.init),
      remaining: headers["x-rate-limit-remaining"].flatMap(Int.init),
      reset: reset, retry: retry, limited: response.status == 429 || rateLimited(response.body),
      received: now)
  }

  private static func rateLimited(_ body: Data) -> Bool {
    func containsLimit(_ data: Data) -> Bool {
      guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return false }
      let errors = object["errors"] as? [[String: Any]] ?? []
      let error = object["error"] as? [String: Any] ?? object
      return (errors + [error]).contains {
        $0["code"] as? Int == 88 || $0["code"] as? String == "88"
      }
    }
    guard body.range(of: Data("88".utf8)) != nil else { return false }
    return containsLimit(body) || body.split(separator: 10).contains { containsLimit(Data($0)) }
  }

  private func strato(
    _ request: PostTranslationRequest, browser: BrowserProfile,
    observe: @escaping @Sendable (NetworkResponse) -> Void
  ) async throws -> Translation {
    guard let record = EndpointRegistry.bundled.reviewed(.rweb099Web1)
    else { throw PostTranslationError.unavailable }
    let url = try record.translationURL(post: request.post.postID, language: request.target)
    let profile = try ReviewedTypeaheadCatalog.make(record, url: url, browser: browser)
    guard
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PostTranslationError.unavailable }
    let characters = Mutex(0)
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: request.owner, browser: browser, challengePolicy: .recoverAndReplay,
      observeHTTP: observe,
      record: { failure, status in
        sender.recordTranslation(
          contractID: record.contractID, failure: failure, status: status,
          characters: characters.withLock { $0 })
      }, build: { URLRequest(url: url) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          let data = envelope.data?.objectValue,
          data["id_str"]?.stringValue == request.post.postID,
          let text = data["translation"]?.stringValue.map(SourceHTML.decodeEntitiesOnce),
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw TranslationDecodeError.unreadable }
        characters.withLock { $0 = text.count }
        return Translation(
          sourceRevision: request.textRevision, text: text, detectedSource: nil,
          provider: request.providerKey, providerDisplayName: "X · Strato")
      })
  }

  private func send(
    _ request: PostTranslationRequest, profile: TranslationRequestProfile, browser: BrowserProfile,
    observe: @escaping @Sendable (NetworkResponse) -> Void
  ) async throws -> Translation {
    let endpoint = profile.endpoint
    let body = try profile.body(request.post.postID, request.target)
    let contentType = profile.contentType
    let sender = sender
    let contractID = endpoint.key.contractID
    let characters = Mutex(0)
    return try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: request.owner, browser: browser, challengePolicy: .recoverAndReplay,
      observeHTTP: observe,
      record: { failure, status in
        record(failure: failure, status: status, characters: characters.withLock { $0 })
      },
      build: { .post(endpoint.baseURL, body: body, contentType: contentType) },
      decode: { envelope in
        sender.observeResponse(contractID, Self.lines(envelope.body))
        guard let document = XPostTranslation.decode(envelope.body) else {
          throw TranslationDecodeError.unreadable
        }
        characters.withLock { $0 = document.rawText.count }
        return Translation(
          sourceRevision: request.textRevision, text: document.rawText, detectedSource: nil,
          provider: Translation.xProvider, entities: document.entities)
      })
  }

  /// Each line as a JSON value, or a string where a line is not JSON, for Debug fixtures.
  static func lines(_ data: Data) -> JSONValue {
    let text = String(decoding: data, as: UTF8.self)
    return .array(
      text.split(whereSeparator: \.isNewline).map { line in
        (try? JSONValue.parse(Data(line.utf8))) ?? .string(String(line))
      })
  }

  private func record(failure: (any Error)?, status: Int?, characters: Int) {
    sender.recordTranslation(
      contractID: XPostTranslation.contractID, failure: failure, status: status,
      characters: characters)
  }
}

enum TranslationDecodeError: Error { case unreadable }
