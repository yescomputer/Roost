import Foundation
public import RoostDomain
public import RoostNetworking

/// Isolated app-side cloud translation client for OpenAI-compatible Chat Completions,
/// Anthropic Messages, Gemini Developer API `generateContent`, and DeepL text translation.
///
/// Uses an isolated `HTTPTransport` with no X session headers, cookies, credential storage, or
/// redirect following. Real post translation requires explicit per-service destination
/// authorization before any network call is attempted.
public struct CloudPostTranslator: CloudTranslationTesting {
  public static let maximumResponseBytes = 512 * 1024
  private static let requestTimeoutSeconds: TimeInterval = 30
  private static let anthropicVersion = "2023-06-01"

  private let transport: any HTTPTransport
  private let keyStore: any TranslationAPIKeyStoring

  public init(
    transport: any HTTPTransport,
    keyStore: any TranslationAPIKeyStoring
  ) {
    self.transport = transport
    self.keyStore = keyStore
  }

  /// Translates a real post or quote body using an authorized configured cloud service.
  public func translatePost(
    _ request: PostTranslationRequest,
    service: CloudTranslationService
  ) async throws(PostTranslationError) -> Translation {
    guard service.isAuthorizedForCurrentDestination else {
      throw .unauthorized
    }
    guard service.isValidConfiguration else {
      throw .endpointOrModel
    }
    guard let sourceText = request.sourceText,
      !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw .failed
    }
    let apiKey: String?
    do {
      apiKey = try await keyStore.readKey(for: service.id)
    } catch {
      throw .missingAPIKey
    }
    guard let apiKey, !apiKey.isEmpty else {
      throw .missingAPIKey
    }
    guard !Task.isCancelled else { throw .failed }
    let output = try await execute(
      service: service, apiKey: apiKey, sourceText: sourceText, targetLanguage: request.target)
    return Translation(
      sourceRevision: request.textRevision,
      text: output.text,
      detectedSource: output.detectedSource,
      provider: service.providerKey,
      providerDisplayName: service.displayName)
  }

  /// Explicit configuration test using a fixed built-in synthetic sample post.
  /// Never reads or transmits real user posts.
  public func testConfiguration(
    _ service: CloudTranslationService,
    apiKey: String?,
    targetLanguage: String
  ) async -> Result<Translation, PostTranslationError> {
    guard service.isValidConfiguration else {
      return .failure(.endpointOrModel)
    }
    let resolvedKey: String?
    let supplied = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let supplied, !supplied.isEmpty {
      resolvedKey = supplied
    } else {
      resolvedKey = try? await keyStore.readKey(for: service.id)
    }
    guard let key = resolvedKey, !key.isEmpty else {
      return .failure(.missingAPIKey)
    }
    let sample = TranslationPrompt.syntheticSampleText(forTarget: targetLanguage)
    do {
      let output = try await execute(
        service: service, apiKey: key, sourceText: sample, targetLanguage: targetLanguage)
      return .success(
        Translation(
          sourceRevision: Translation.revision(of: sample),
          text: output.text,
          detectedSource: output.detectedSource,
          provider: service.providerKey,
          providerDisplayName: service.displayName))
    } catch {
      return .failure(error)
    }
  }

  private struct ProviderOutput {
    let text: String
    let detectedSource: String?
  }

  private func execute(
    service: CloudTranslationService,
    apiKey: String,
    sourceText: String,
    targetLanguage: String
  ) async throws(PostTranslationError) -> ProviderOutput {
    let urlRequest = try buildRequest(
      service: service, apiKey: apiKey, sourceText: sourceText, targetLanguage: targetLanguage)
    let response: NetworkResponse
    do {
      response = try await transport.send(
        urlRequest, maximumBytes: Self.maximumResponseBytes, priority: .interactive)
    } catch is CancellationError {
      throw .failed
    } catch TransportError.insecureURL, TransportError.invalidConfiguration {
      throw .endpointOrModel
    } catch TransportError.responseTooLarge, TransportError.invalidResponse {
      throw .invalidOutput
    } catch let error as URLError {
      switch error.code {
      case .cannotFindHost, .unsupportedURL, .badURL:
        throw .endpointOrModel
      default:
        throw .network
      }
    } catch {
      throw .network
    }

    switch response.status {
    case 200:
      if let expectedURL = urlRequest.url, response.url != expectedURL {
        throw .endpointOrModel
      }
      return try decodeResponse(service.kind, data: response.body)
    case 401, 403:
      throw .authentication
    case 429, 456, 529:
      throw .quotaOrRateLimit
    case 300...399, 400, 404, 405, 422:
      throw .endpointOrModel
    default:
      throw .network
    }
  }

  func buildRequest(
    service: CloudTranslationService,
    apiKey: String,
    sourceText: String,
    targetLanguage: String
  ) throws(PostTranslationError) -> URLRequest {
    guard let url = service.resolvedEndpointURL else {
      throw .endpointOrModel
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = Self.requestTimeoutSeconds
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.httpShouldHandleCookies = false
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let payload: [String: Any]
    switch service.kind {
    case .x:
      throw .unavailable
    case .openAICompatible:
      let model = service.trimmedModel
      guard !model.isEmpty else { throw .endpointOrModel }
      request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
      payload = [
        "model": model,
        "messages": [
          [
            "role": "system",
            "content": TranslationPrompt.systemInstruction(targetLanguage: targetLanguage),
          ],
          [
            "role": "user",
            "content": TranslationPrompt.userPayload(for: sourceText),
          ],
        ],
      ]
    case .anthropic:
      let model = service.trimmedModel
      guard !model.isEmpty else { throw .endpointOrModel }
      request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
      request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
      var body: [String: Any] = [
        "model": model,
        "max_tokens": 4096,
        "system": TranslationPrompt.systemInstruction(targetLanguage: targetLanguage),
        "messages": [
          [
            "role": "user",
            "content": TranslationPrompt.userPayload(for: sourceText),
          ]
        ],
      ]
      if let geo = service.trimmedInferenceGeo {
        body["inference_geo"] = geo
      }
      payload = body
    case .gemini:
      guard !service.trimmedModel.isEmpty else { throw .endpointOrModel }
      request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
      payload = [
        "systemInstruction": [
          "parts": [
            ["text": TranslationPrompt.systemInstruction(targetLanguage: targetLanguage)]
          ]
        ],
        "contents": [
          [
            "role": "user",
            "parts": [
              ["text": TranslationPrompt.userPayload(for: sourceText)]
            ],
          ]
        ],
      ]
    case .deepL:
      request.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
      var body: [String: Any] = [
        "text": [sourceText],
        "target_lang": TranslationTargetLanguage.deepLTarget(for: targetLanguage),
      ]
      if let modelType = service.deepLModelType.wireValue {
        body["model_type"] = modelType
      }
      payload = body
    }

    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    else {
      throw .failed
    }
    request.httpBody = data
    return request
  }

  private func decodeResponse(
    _ kind: TranslationProviderKind, data: Data
  ) throws(PostTranslationError) -> ProviderOutput {
    switch kind {
    case .x:
      throw .unavailable
    case .openAICompatible:
      return try decodeOpenAI(data)
    case .anthropic:
      return try decodeAnthropic(data)
    case .gemini:
      return try decodeGemini(data)
    case .deepL:
      return try decodeDeepL(data)
    }
  }

  private func decodeOpenAI(_ data: Data) throws(PostTranslationError) -> ProviderOutput {
    guard
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let choices = root["choices"] as? [[String: Any]],
      let first = choices.first,
      let message = first["message"] as? [String: Any],
      (first["finish_reason"] as? String).map({ $0 == "stop" }) != false
    else {
      throw .invalidOutput
    }
    let rawText: String
    if let content = message["content"] as? String {
      rawText = content
    } else if let parts = message["content"] as? [[String: Any]] {
      rawText = parts.compactMap { part in
        guard (part["type"] as? String) == "text" else { return nil }
        return part["text"] as? String
      }.joined()
    } else {
      throw .invalidOutput
    }
    guard let cleaned = TranslationPrompt.sanitizeModelOutput(rawText) else {
      throw .invalidOutput
    }
    return ProviderOutput(text: cleaned, detectedSource: nil)
  }

  private func decodeAnthropic(_ data: Data) throws(PostTranslationError) -> ProviderOutput {
    guard
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let blocks = root["content"] as? [[String: Any]],
      (root["stop_reason"] as? String).map({ $0 == "end_turn" || $0 == "stop_sequence" }) != false
    else {
      throw .invalidOutput
    }
    let rawText = blocks.compactMap { block -> String? in
      guard (block["type"] as? String) == "text" else { return nil }
      return block["text"] as? String
    }.joined()
    guard let cleaned = TranslationPrompt.sanitizeModelOutput(rawText) else {
      throw .invalidOutput
    }
    return ProviderOutput(text: cleaned, detectedSource: nil)
  }

  private func decodeGemini(_ data: Data) throws(PostTranslationError) -> ProviderOutput {
    guard
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let candidates = root["candidates"] as? [[String: Any]],
      let first = candidates.first,
      (first["finishReason"] as? String).map({ $0 == "STOP" }) != false,
      let content = first["content"] as? [String: Any],
      let parts = content["parts"] as? [[String: Any]]
    else {
      throw .invalidOutput
    }
    let rawText = parts.compactMap { part -> String? in
      if (part["thought"] as? Bool) == true { return nil }
      return part["text"] as? String
    }.joined()
    guard let cleaned = TranslationPrompt.sanitizeModelOutput(rawText) else {
      throw .invalidOutput
    }
    return ProviderOutput(text: cleaned, detectedSource: nil)
  }

  private func decodeDeepL(_ data: Data) throws(PostTranslationError) -> ProviderOutput {
    guard
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let translations = root["translations"] as? [[String: Any]],
      let first = translations.first,
      let text = first["text"] as? String,
      let cleaned = TranslationPrompt.sanitizeModelOutput(text)
    else {
      throw .invalidOutput
    }
    let detected = TranslationSkipLanguages.normalizeCode(
      first["detected_source_language"] as? String)
    return ProviderOutput(text: cleaned, detectedSource: detected)
  }
}
