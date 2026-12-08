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

/// X's built-in translation (X-REST-32, D9): sent through the account's own request context,
/// with the web client's token and a verified transaction ID, and only once the pipeline's gate
/// allows the reviewed record. The result is bound to the text revision the page asked for.
public struct LivePostTranslator: PostTranslating {
  private let sender: LiveRequestSender
  private let catalog: ReviewedTranslationCatalog?
  private let challenges: ChallengeCoordinator

  /// `report` receives a value-free record of every attempt; the context's response observer
  /// (Debug probes only) receives each raw answer to make redacted fixtures from.
  public init(
    context: LiveRequestContext,
    catalog: ReviewedTranslationCatalog?
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    guard let catalog, let browser = await sender.service.browserProfile(for: request.owner),
      let profile = catalog.translation(browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw .unavailable }
    do {
      return try await send(request, profile: profile, browser: browser)
    } catch {
      throw .failed
    }
  }

  private func send(
    _ request: PostTranslationRequest, profile: TranslationRequestProfile, browser: BrowserProfile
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
