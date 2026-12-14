import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import Testing

struct CloudTranslationTests {
  private actor MockKeyStore: TranslationAPIKeyStoring {
    var keys: [UUID: String] = [:]
    init(_ initial: [UUID: String] = [:]) { keys = initial }
    func readKey(for serviceID: UUID) async throws -> String? { keys[serviceID] }
    func saveKey(_ key: String, for serviceID: UUID) async throws { keys[serviceID] = key }
    func removeKey(for serviceID: UUID) async throws { keys.removeValue(forKey: serviceID) }
    func hasKey(for serviceID: UUID) async -> Bool { keys[serviceID] != nil }
  }

  private actor RecordingTransport: HTTPTransport {
    var requests: [URLRequest] = []
    let handler: @Sendable (URLRequest) async throws -> NetworkResponse
    init(_ handler: @escaping @Sendable (URLRequest) async throws -> NetworkResponse) {
      self.handler = handler
    }
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      requests.append(request)
      return try await handler(request)
    }
  }

  private actor SpyXTranslator: PostTranslating {
    var calls = 0
    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> Translation
    {
      calls += 1
      return Translation(
        sourceRevision: request.textRevision, text: "X translation", detectedSource: nil,
        provider: Translation.xProvider)
    }
  }

  private let owner = AccountRef(id: AccountID(userID: "reader-1"), sessionGeneration: 1)

  @Test func openAICompatibleAnthropicGeminiAndDeepLRequestsAndIsolation() async throws {
    let openAI = authorized(
      CloudTranslationService(
        name: "My OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
        model: "gpt-4o-mini"))
    let anthropic = authorized(
      CloudTranslationService(
        name: "My Claude", kind: .anthropic, baseURL: "https://api.anthropic.com",
        model: "claude-sonnet-4-5", anthropicInferenceGeo: "us"))
    let gemini = authorized(
      CloudTranslationService(
        name: "My Gemini", kind: .gemini,
        baseURL: "https://generativelanguage.googleapis.com", model: "gemini-2.5-flash"))
    let deepL = authorized(
      CloudTranslationService(
        name: "My DeepL JP", kind: .deepL, baseURL: DeepLEndpointPreset.proJapan.defaultBaseURL,
        deepLPreset: .proJapan, deepLModelType: .qualityOptimized))

    let keys = MockKeyStore([
      openAI.id: "sk-openai-test",
      anthropic.id: "sk-ant-test",
      gemini.id: "gm-key-test",
      deepL.id: "dl-key-test",
    ])
    let transport = RecordingTransport { request in
      let url = try #require(request.url)
      // Verify strict isolation: no X session cookies or headers are ever sent.
      #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
      #expect(request.value(forHTTPHeaderField: "x-csrf-token") == nil)
      #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == nil)
      #expect(!request.httpShouldHandleCookies)

      let json = try #require(
        request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })

      if url.path.hasSuffix("/chat/completions") {
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-openai-test")
        #expect(json["model"] as? String == "gpt-4o-mini")
        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect(messages[1]["role"] as? String == "user")
        #expect(messages[1]["content"] as? String == "Bonjour le monde")
        return NetworkResponse(
          url: url, status: 200,
          body: Data(#"{"choices":[{"message":{"content":"你好，世界"}}]}"#.utf8))
      }
      if url.path.hasSuffix("/v1/messages") {
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(json["inference_geo"] as? String == "us")
        #expect(json["system"] is String)
        return NetworkResponse(
          url: url, status: 200,
          body: Data(#"{"content":[{"type":"text","text":"来自 Claude 的译文"}]}"#.utf8))
      }
      if url.path.contains(":generateContent") {
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "gm-key-test")
        #expect(url.query == nil)
        #expect(json["systemInstruction"] != nil)
        return NetworkResponse(
          url: url, status: 200,
          body: Data(
            #"{"candidates":[{"content":{"parts":[{"thought":true,"text":"internal"},{"text":"来自 Gemini 的译文"}]}}]}"#
              .utf8))
      }
      if url.path.hasSuffix("/v2/translate") {
        #expect(url.host == "api-jp.deepl.com")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "DeepL-Auth-Key dl-key-test")
        #expect(json["text"] as? [String] == ["Bonjour le monde"])
        #expect(json["target_lang"] as? String == "ZH-HANS")
        #expect(json["model_type"] as? String == "quality_optimized")
        #expect(json["system"] == nil && json["messages"] == nil)
        return NetworkResponse(
          url: url, status: 200,
          body: Data(
            #"{"translations":[{"detected_source_language":"FR","text":"DeepL 译文"}]}"#.utf8))
      }
      Issue.record("Unexpected URL \(url)")
      return NetworkResponse(url: url, status: 404)
    }

    let cloud = CloudPostTranslator(transport: transport, keyStore: keys)
    func makeReq(for svc: CloudTranslationService) -> PostTranslationRequest {
      PostTranslationRequest(
        owner: owner, post: PostIdentity(postID: "p1"), textRevision: "rev-1", target: "zh-Hans",
        sourceText: "Bonjour le monde", providerKey: svc.providerKey,
        configurationFingerprint: svc.configurationFingerprint)
    }

    let r1 = try await cloud.translatePost(makeReq(for: openAI), service: openAI)
    #expect(r1.text == "你好，世界" && r1.providerDisplayName == "My OpenAI")

    let r2 = try await cloud.translatePost(makeReq(for: anthropic), service: anthropic)
    #expect(r2.text == "来自 Claude 的译文" && r2.providerDisplayName == "My Claude")

    let r3 = try await cloud.translatePost(makeReq(for: gemini), service: gemini)
    #expect(r3.text == "来自 Gemini 的译文" && r3.providerDisplayName == "My Gemini")

    let r4 = try await cloud.translatePost(makeReq(for: deepL), service: deepL)
    #expect(
      r4.text == "DeepL 译文" && r4.detectedSource == "fr" && r4.providerDisplayName == "My DeepL JP")
  }

  @Test func unauthorizedDestinationBlocksPostTransmissionWithoutNetworkOrFallback() async throws {
    let unauthorized = CloudTranslationService(
      name: "Unauth OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini", authorizedDestination: nil)
    let keys = MockKeyStore([unauthorized.id: "sk-test"])
    let transport = RecordingTransport { req in
      Issue.record("Transport must never be called when destination is unauthorized")
      return NetworkResponse(url: try #require(req.url), status: 200)
    }
    let cloud = CloudPostTranslator(transport: transport, keyStore: keys)
    let xSpy = SpyXTranslator()
    let config = TranslationServiceConfiguration(
      selection: .cloud(unauthorized.id), services: [unauthorized])
    let router = RoutingPostTranslator(
      xTranslator: xSpy, cloudTranslator: cloud, configuration: { config })

    let request = PostTranslationRequest(
      owner: owner, post: PostIdentity(postID: "p1"), textRevision: "rev-1", target: "zh-Hans",
      sourceText: "Sensitive post", providerKey: unauthorized.providerKey,
      configurationFingerprint: unauthorized.configurationFingerprint)

    await #expect(throws: PostTranslationError.unauthorized) {
      _ = try await router.translate(request)
    }
    #expect(await transport.requests.isEmpty)
    #expect(await xSpy.calls == 0)
  }

  /// Status and output mappings are tabled in `configurationTestMapsHTTPStatusToAnActionableError`
  /// and `incompleteModelOutputIsRejected`.
  @Test func configurationTestTranslatesFixedSyntheticSampleAndMapsActionableErrors() async {
    let service = CloudTranslationService(
      name: "Test OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini")
    let keys = MockKeyStore()

    // 1. Missing API key fails before network.
    let noKeyTransport = RecordingTransport { req in
      Issue.record("No network request expected without API key")
      return NetworkResponse(url: req.url!, status: 200)
    }
    let noKeyResult = await CloudPostTranslator(transport: noKeyTransport, keyStore: keys)
      .testConfiguration(service, apiKey: nil, targetLanguage: "zh-Hans")
    #expect(noKeyResult == .failure(.missingAPIKey))
    #expect(await noKeyTransport.requests.isEmpty)

    // 2. Success uses only the fixed built-in synthetic sample text.
    let okTransport = RecordingTransport { req in
      let json = try #require(
        req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
      let messages = try #require(json["messages"] as? [[String: Any]])
      #expect(
        messages.last?["content"] as? String
          == TranslationPrompt.syntheticSampleText(forTarget: "zh-Hans"))
      return NetworkResponse(
        url: req.url!, status: 200,
        body: Data(#"{"choices":[{"message":{"content":"今天读完了一本好书。"}}]}"#.utf8))
    }
    let okResult = await CloudPostTranslator(transport: okTransport, keyStore: keys)
      .testConfiguration(service, apiKey: "sk-test", targetLanguage: "zh-Hans")
    if case .success(let translated) = okResult {
      #expect(translated.text == "今天读完了一本好书。")
      #expect(translated.providerDisplayName == "Test OpenAI")
    } else {
      Issue.record("Expected success result")
    }
  }

  @Test(arguments: [
    (401, PostTranslationError.authentication), (403, .authentication), (404, .endpointOrModel),
    (400, .endpointOrModel), (302, .endpointOrModel), (429, .quotaOrRateLimit),
    (456, .quotaOrRateLimit),
  ])
  func configurationTestMapsHTTPStatusToAnActionableError(
    status: Int, expected: PostTranslationError
  ) async {
    let service = CloudTranslationService(
      name: "Test OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini")
    let transport = RecordingTransport { req in
      NetworkResponse(url: req.url!, status: status, body: Data())
    }
    let result = await CloudPostTranslator(transport: transport, keyStore: MockKeyStore())
      .testConfiguration(service, apiKey: "sk-test", targetLanguage: "zh-Hans")
    #expect(result == .failure(expected))
  }

  @Test(arguments: [
    (TranslationProviderKind.openAICompatible, #"{"choices":[{"message":{"content":"   "}}]}"#),
    (.openAICompatible, "not-json"),
    (
      .openAICompatible,
      #"{"choices":[{"finish_reason":"length","message":{"content":"Partial"}}]}"#
    ),
    (.anthropic, #"{"stop_reason":"max_tokens","content":[{"type":"text","text":"Partial"}]}"#),
    (
      .gemini,
      #"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"Partial"}]}}]}"#
    ),
  ])
  func incompleteModelOutputIsRejected(kind: TranslationProviderKind, body: String) async throws {
    let service = CloudTranslationService(name: "Sample", kind: kind, model: "sample-model")
    let transport = RecordingTransport { request in
      NetworkResponse(url: try #require(request.url), status: 200, body: Data(body.utf8))
    }
    let result = await CloudPostTranslator(transport: transport, keyStore: MockKeyStore())
      .testConfiguration(service, apiKey: "test-key", targetLanguage: "zh-Hans")
    #expect(result == .failure(.invalidOutput))
  }

  private func authorized(_ service: CloudTranslationService) -> CloudTranslationService {
    var copy = service
    copy.authorizedDestination = copy.normalizedDestination
    return copy
  }
}
