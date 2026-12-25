import Foundation
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostTestSupport
import Testing

@testable import RoostLive

struct ArticleTranslationTests {
  private struct Keys: TranslationAPIKeyStoring {
    func hasKey(for serviceID: UUID) async -> Bool { true }
    func readKey(for serviceID: UUID) async throws -> String? { "synthetic" }
    func saveKey(_ key: String, for serviceID: UUID) async throws {}
    func removeKey(for serviceID: UUID) async throws {}
  }

  private struct X: PostTranslating {
    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> Translation
    {
      Issue.record("Unexpected call to X")
      throw .unavailable
    }
  }

  private func service(_ kind: TranslationProviderKind = .deepL) -> CloudTranslationService {
    var service = CloudTranslationService(name: "Test", kind: kind, model: "test")
    service.authorizedDestination = service.normalizedDestination
    return service
  }

  private func request(
    _ text: String, _ service: CloudTranslationService, post: String = "article",
    session: UInt64 = 1
  ) -> PostTranslationRequest {
    var request = PostTranslationRequest(
      owner: AccountRef(id: AccountID(userID: "reader"), sessionGeneration: session),
      post: PostIdentity(postID: post), textRevision: Translation.revision(of: text),
      target: "zh-Hans", sourceText: text, providerKey: service.providerKey,
      configurationFingerprint: service.configurationFingerprint)
    request.isArticle = true
    return request
  }

  private func reader(_ service: CloudTranslationService, _ stub: StubHTTPTransport)
    -> SharedPostTranslator
  {
    let route = RoutingPostTranslator(
      xTranslator: X(), cloudTranslator: CloudPostTranslator(transport: stub, keyStore: Keys())
    ) {
      var configuration = TranslationServiceConfiguration(services: [service])
      configuration.articleSelection = .cloud(service.id)
      return configuration
    }
    return SharedPostTranslator(source: route)
  }

  private func echo() -> StubHTTPTransport {
    StubHTTPTransport { request, _ in
      let payload = try JSONDecoder().decode(DeepLBody.self, from: request.httpBody ?? Data())
      let values = payload.text.map { ["text": $0] }
      return .init(
        url: try #require(request.url), status: 200,
        body: try JSONEncoder().encode(["translations": values]))
    }
  }

  private struct DeepLBody: Decodable { let text: [String] }

  @Test func shortParagraphsBatchAndCacheIndividually() async throws {
    let service = service()
    let stub = echo()
    let translator = reader(service, stub)
    let requests = ["First", "Second", "Third", "Fourth"].map { request($0, service) }
    await withTaskGroup(of: Void.self) { group in
      for input in requests {
        group.addTask { _ = try? await translator.translate(input) }
      }
    }
    for input in requests {
      #expect(translator.cachedTranslation(for: input)?.text == input.sourceText)
      #expect(try await translator.translate(input).text == input.sourceText)
    }
    let sent = await stub.sent
    #expect(sent.count == 1)
    let payload = try JSONDecoder().decode(DeepLBody.self, from: #require(sent.first?.httpBody))
    #expect(payload.text.sorted() == requests.compactMap(\.sourceText).sorted())
    #expect(sent.first?.httpShouldHandleCookies == false)
  }

  @Test func sessionsAndArticlesNeverShareABatch() async throws {
    let service = service()
    let stub = echo()
    let translator = reader(service, stub)
    async let first = translator.translate(request("one", service))
    async let second = translator.translate(request("two", service, post: "elsewhere"))
    async let third = translator.translate(request("three", service, session: 2))
    _ = try await (first, second, third)
    #expect(await stub.sent.count == 3)
  }

  @Test func longParagraphPreservesBoundariesAndOrder() async throws {
    let service = service()
    let stub = echo()
    let translator = reader(service, stub)
    let sentence = String(repeating: "🌿", count: 465) + "。"
    let text = sentence + "\n  " + String(repeating: "👩🏽‍💻", count: 1480) + " spring\n  "
    let result = try await translator.translate(request(text, service))
    #expect(result.text == text)
    let batches = try await stub.sent.map {
      try JSONDecoder().decode(DeepLBody.self, from: #require($0.httpBody)).text
    }
    #expect(batches.first?.first == sentence)
    #expect(batches.count == 2)
    for batch in batches {
      #expect(batch.count <= 4)
      #expect(batch.joined().count <= 1600)
      #expect(batch.allSatisfy { $0.count <= 700 && !$0.isEmpty })
    }
  }

  @Test func missingLastPartDoesNotCacheAPartialTranslation() async throws {
    let service = service()
    let stub = StubHTTPTransport { request, _ in
      let payload = try JSONDecoder().decode(DeepLBody.self, from: request.httpBody ?? Data())
      let values = payload.text.count == 2 ? [["text": "a"], ["text": "b"]] : []
      return .init(
        url: try #require(request.url), status: 200,
        body: try JSONEncoder().encode(["translations": values]))
    }
    let translator = reader(service, stub)
    let input = request(String(repeating: "x", count: 1900), service)
    await #expect(throws: PostTranslationError.invalidOutput) {
      try await translator.translate(input)
    }
    #expect(await stub.sent.count == 2)
    #expect(translator.cachedTranslation(for: input) == nil)
  }

  @Test(arguments: [TranslationProviderKind.openAICompatible, .anthropic, .gemini])
  func modelResponsesMatchByIDAndRejectDuplicates(kind: TranslationProviderKind) async throws {
    let service = service(kind)
    let stub = StubHTTPTransport()
    let cloud = CloudPostTranslator(transport: stub, keyStore: Keys())
    let url = try #require(service.resolvedEndpointURL)
    for id in [0, 1] {
      let output = #"[{"id":1,"text":"二"},{"id":\#(id),"text":"一"}]"#
      let body: [String: Any]
      switch kind {
      case .anthropic: body = ["content": [["type": "text", "text": output]]]
      case .gemini: body = ["candidates": [["content": ["parts": [["text": output]]]]]]
      default: body = ["choices": [["message": ["content": output]]]]
      }
      await stub.append(
        .init(url: url, status: 200, body: try JSONSerialization.data(withJSONObject: body)))
    }
    let first = try await cloud.translateArticle(["one", "two"], target: "zh", service: service)
    #expect(first == ["一", "二"])
    await #expect(throws: PostTranslationError.invalidOutput) {
      try await cloud.translateArticle(["one", "two"], target: "zh", service: service)
    }
    let wire = String(decoding: try #require(await stub.sent.first?.httpBody), as: UTF8.self)
    #expect(wire.contains("one") && wire.contains("two") && wire.contains("JSON array"))
  }

  @Test func postRejectsMissingFinalParagraphAndRetriesWithoutCachingPartialText() async throws {
    let service = service()
    let stub = StubHTTPTransport()
    let translator = reader(service, stub)
    let url = try #require(service.resolvedEndpointURL)
    var post = request("First\r\n\r\n  Not 35 kg", service)
    post.isArticle = false
    for lines in [["首段"], ["首段", "不是 ３５ 千克"]] {
      let rows = lines.map { ["text": $0, "detected_source_language": "EN"] }
      await stub.append(
        .init(url: url, status: 200, body: try JSONEncoder().encode(["translations": rows])))
    }
    let input = post
    await #expect(throws: PostTranslationError.invalidOutput) {
      try await translator.translate(input)
    }
    let complete = try await translator.translate(input)
    #expect(complete.text == "首段\r\n\r\n  不是 ３５ 千克")
    #expect(complete.needsNumberReview != true)
    #expect(complete.detectedSource == "en")
    #expect(await stub.sent.count == 2)
  }

  @Test func postChecksStructuredOutputEvenWithNormalFinish() async throws {
    let service = service(.openAICompatible)
    let stub = StubHTTPTransport()
    let client = CloudPostTranslator(transport: stub, keyStore: Keys())
    var post = request("Cost 90 USD\nDo not pay.", service)
    post.isArticle = false
    let input = post
    for text in [
      #"[{"id":0,"text":"九十美元"}]"#, #"[{"id":1,"text":"不要支付。"},{"id":0,"text":"费用 9 美元"}]"#,
    ] {
      let body: [String: Any] = [
        "choices": [["finish_reason": "stop", "message": ["content": text]]]
      ]
      await stub.append(
        .init(
          url: try #require(service.resolvedEndpointURL), status: 200,
          body: try JSONSerialization.data(withJSONObject: body)))
    }
    await #expect(throws: PostTranslationError.invalidOutput) {
      try await client.translatePost(input, service: service)
    }
    let result = try await client.translatePost(input, service: service)
    #expect(result.text == "费用 9 美元\n不要支付。")
    #expect(result.needsNumberReview == true)
  }

  @Test func cancellingLastReaderStopsRemainingBatches() async throws {
    let service = service()
    let (started, signal) = AsyncStream.makeStream(of: Void.self)
    let stub = StubHTTPTransport { request, _ in
      signal.yield()
      try await Task.sleep(for: .seconds(1))
      return .init(
        url: try #require(request.url), status: 200,
        body: Data(#"{"translations":[{"text":"a"},{"text":"b"}]}"#.utf8))
    }
    let translator = reader(service, stub)
    let input = request(String(repeating: "a", count: 2600), service)
    let task = Task { await translator.prefetch(input) }
    for await _ in started { break }
    task.cancel()
    await task.value
    #expect(await stub.sent.count == 1)
    #expect(translator.cachedTranslation(for: input) == nil)
  }

  @Test func revokedDestinationDoesNotSend() async {
    var service = service()
    service.authorizedDestination = nil
    let stub = echo()
    let translator = reader(service, stub)
    let input = request("Private", service)
    await #expect(throws: PostTranslationError.unauthorized) {
      try await translator.translate(input)
    }
    #expect(await stub.sent.isEmpty)
  }
}
