#if DEBUG
  public import Foundation
  import RoostContracts
  public import RoostDomain
  import RoostIdentity
  public import RoostNetworking
  import RoostProtocol
  import Synchronization
  import RoostPlatform

  /// Local UI-test translations: a fixed text for the requested post, bound to the revision the
  /// page sent, so the translation display runs without contacting X.
  public nonisolated struct SyntheticPostTranslator: PostTranslating {
    public init() {}

    public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> Translation
    {
      Translation(
        sourceRevision: request.textRevision,
        text: "Synthetic translation of post \(request.post.postID) (\(request.target)).",
        detectedSource: nil, provider: Translation.xProvider)
    }
  }

  /// In-memory translation API key store for synthetic runs so UI tests never touch Keychain.
  public actor SyntheticTranslationKeyStore: TranslationAPIKeyStoring {
    private var keys: [UUID: String] = [:]
    public init() {}
    public func readKey(for serviceID: UUID) async throws -> String? { keys[serviceID] }
    public func saveKey(_ key: String, for serviceID: UUID) async throws {
      let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw PostTranslationError.missingAPIKey }
      keys[serviceID] = trimmed
    }
    public func removeKey(for serviceID: UUID) async throws { keys.removeValue(forKey: serviceID) }
    public func hasKey(for serviceID: UUID) async -> Bool { keys[serviceID] != nil }
  }

  /// Offline synthetic cloud translation transport for UI/integration tests.
  /// Responds deterministically based on provider endpoint and key without making network calls.
  public nonisolated struct SyntheticCloudTranslationTransport: HTTPTransport {
    public init() {}

    public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      guard let url = request.url, url.scheme?.lowercased() == "https" else {
        throw TransportError.insecureURL
      }
      let auth =
        request.value(forHTTPHeaderField: "Authorization")
        ?? request.value(forHTTPHeaderField: "x-api-key")
        ?? request.value(forHTTPHeaderField: "x-goog-api-key")
        ?? ""
      if auth.contains("invalid-key") {
        return NetworkResponse(url: url, status: 401, body: Data(#"{"error":"unauthorized"}"#.utf8))
      }
      if auth.contains("quota-key") {
        return NetworkResponse(url: url, status: 429, body: Data(#"{"error":"rate_limit"}"#.utf8))
      }
      let path = url.path
      let bodyObject =
        (try? request.httpBody.flatMap {
          try JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }) ?? [:]

      if path.hasSuffix("/chat/completions") {
        let model = bodyObject["model"] as? String ?? ""
        if model == "missing-model" {
          return NetworkResponse(url: url, status: 404, body: Data(#"{"error":"model"}"#.utf8))
        }
        let messages = bodyObject["messages"] as? [[String: Any]] ?? []
        let source = messages.last?["content"] as? String ?? ""
        let payload: [String: Any] = [
          "choices": [["message": ["content": "[OpenAI] \(source)"]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return NetworkResponse(url: url, status: 200, body: data)
      }
      if path.hasSuffix("/messages") {
        let messages = bodyObject["messages"] as? [[String: Any]] ?? []
        let source = messages.last?["content"] as? String ?? ""
        let payload: [String: Any] = [
          "content": [["type": "text", "text": "[Anthropic] \(source)"]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return NetworkResponse(url: url, status: 200, body: data)
      }
      if path.contains(":generateContent") {
        let contents = bodyObject["contents"] as? [[String: Any]] ?? []
        let parts = contents.first?["parts"] as? [[String: Any]] ?? []
        let source = parts.first?["text"] as? String ?? ""
        let payload: [String: Any] = [
          "candidates": [["content": ["parts": [["text": "[Gemini] \(source)"]]]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return NetworkResponse(url: url, status: 200, body: data)
      }
      if path.hasSuffix("/translate") {
        let texts = bodyObject["text"] as? [String] ?? []
        let source = texts.first ?? ""
        let payload: [String: Any] = [
          "translations": [["detected_source_language": "EN", "text": "[DeepL] \(source)"]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return NetworkResponse(url: url, status: 200, body: data)
      }
      return NetworkResponse(url: url, status: 404, body: Data())
    }
  }
#endif
