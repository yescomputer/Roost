import Foundation
import RoostIdentity
import RoostText
import Testing

@testable import RoostDomain

struct TranslationTests {
  private actor CountingTranslator: PostTranslating {
    var count = 0
    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> Translation
    {
      count += 1
      return Translation(
        sourceRevision: request.textRevision, text: "translated", detectedSource: nil, provider: "x"
      )
    }
  }
  @Test func sharedTranslationsReuseOnlyTheSameSessionTextAndTarget() async throws {
    let source = CountingTranslator()
    let translator = SharedPostTranslator(source: source)
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    func request(_ owner: AccountRef, revision: String = "one", target: String = "en")
      -> PostTranslationRequest
    {
      PostTranslationRequest(
        owner: owner, post: PostIdentity(postID: "post"), textRevision: revision, target: target)
    }
    _ = try await translator.translate(request(owner))
    _ = try await translator.translate(request(owner))
    #expect(await source.count == 1)
    _ = try await translator.translate(request(owner, revision: "two"))
    _ = try await translator.translate(request(owner, target: "zh"))
    _ = try await translator.translate(request(AccountRef(id: owner.id, sessionGeneration: 2)))
    #expect(await source.count == 4)
  }

  @Test func translationsStayBoundToTheirSourceRevision() {
    let translation = Translation(
      sourceRevision: "rev-1", text: "Released today", detectedSource: "zh", provider: "x")
    #expect(translation.applies(to: "rev-1"))
    #expect(!translation.applies(to: "rev-2"))
    let revision = Translation.revision(of: "今天发布")
    #expect(revision == Translation.revision(of: "今天发布"))
    #expect(revision != Translation.revision(of: "今天发布。"))
    #expect(revision.count == 64)
  }

  /// X's translation takes only the post ID and the lowercase target language, as JSON text; the
  /// displayed text only fixes the revision the result belongs to.
  @Test func xTranslationBodyCarriesThePostAndTargetOnly() throws {
    let body = try XPostTranslation.body(postID: "1790000000000000001", target: "ZH")
    #expect(
      String(decoding: body, as: UTF8.self)
        == #"{"content_type":"POST","dst_lang":"zh","id":"1790000000000000001"}"#)
    #expect(XPostTranslation.contentType == "text/plain;charset=UTF-8")
    #expect(XPostTranslation.target(for: "zh-Hans-CN") == "zh")
    #expect(XPostTranslation.target(for: "en-US") == "en")
    #expect(XPostTranslation.target(for: "ja") == "ja")
  }

  /// API keys and provider secrets never enter portable preferences or transfers.
  @Test func translationSecretsNeverEnterPreferencesOrTransfers() throws {
    let rawKeys = PreferenceKey.allCases.map(\.rawValue)
    #expect(
      !rawKeys.contains { $0.lowercased().contains("apikey") || $0.lowercased().contains("secret") }
    )
    #expect(
      PreferenceKey.translationDisplayMode.defaultValue
        == TranslationDisplayMode.translation.rawValue)
    #expect(
      PreferenceKey.translationTargetLanguage.defaultValue
        == TranslationTargetLanguage.appLocaleCode)
    #expect(PreferenceKey.translationSkipLanguages.defaultValue == "")
    #expect(PreferenceKey.autoTranslateTimelinePosts.defaultValue == "on")
    #expect(PreferenceKey.autoTranslateReplies.defaultValue == "on")
    #expect(PreferenceKey.autoTranslateQuotes.defaultValue == "on")
    let encoded = try PreferenceTransfer.encode(
      PreferenceSnapshot(
        scope: .device,
        values: [
          .translationDisplayMode: "bilingual",
          .translationTargetLanguage: "en",
          .translationSkipLanguages: "zh,ja",
          .autoTranslateQuotes: "off",
        ]))
    let decoded = try PreferenceTransfer.decode(encoded)
    #expect(decoded.values[.translationDisplayMode] == "bilingual")
    #expect(decoded.values[.translationTargetLanguage] == "en")
    #expect(decoded.values[.translationSkipLanguages] == "ja,zh")
    #expect(decoded.values[.autoTranslateQuotes] == "off")
  }

  @Test func cloudServiceEndpointsAuthorizationAndFingerprints() {
    var openAI = CloudTranslationService(
      name: "Work OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini")
    #expect(
      openAI.resolvedEndpointURL?.absoluteString
        == "https://api.openai.com/v1/chat/completions")
    #expect(openAI.isValidConfiguration)
    #expect(!openAI.isAuthorizedForCurrentDestination)
    openAI.authorizedDestination = openAI.normalizedDestination
    #expect(openAI.isAuthorizedForCurrentDestination)

    // Changing API address invalidates authorization and changes configurationFingerprint.
    let fpBefore = openAI.configurationFingerprint
    openAI.baseURL = "https://proxy.example.test/v1"
    #expect(!openAI.isAuthorizedForCurrentDestination)
    #expect(openAI.reconcilingAuthorization().authorizedDestination == nil)
    #expect(openAI.configurationFingerprint != fpBefore)

    // Non-HTTPS or embedded userinfo endpoints are rejected.
    let insecure = CloudTranslationService(
      name: "Bad", kind: .openAICompatible, baseURL: "http://api.openai.com/v1", model: "gpt")
    #expect(insecure.resolvedEndpointURL == nil)
    #expect(!insecure.isValidConfiguration)

    let anthropic = CloudTranslationService(
      name: "Claude", kind: .anthropic, baseURL: "https://api.anthropic.com",
      model: "claude-sonnet-4-5", anthropicInferenceGeo: "us")
    #expect(
      anthropic.resolvedEndpointURL?.absoluteString == "https://api.anthropic.com/v1/messages")
    var anthropicGlobal = anthropic
    anthropicGlobal.anthropicInferenceGeo = nil
    #expect(anthropic.configurationFingerprint != anthropicGlobal.configurationFingerprint)

    let gemini = CloudTranslationService(
      name: "Gemini", kind: .gemini,
      baseURL: "https://generativelanguage.googleapis.com", model: "gemini-2.5-flash")
    #expect(
      gemini.resolvedEndpointURL?.absoluteString
        == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent"
    )

    let deepLJP = CloudTranslationService(
      name: "DeepL JP", kind: .deepL, baseURL: DeepLEndpointPreset.proJapan.defaultBaseURL,
      deepLPreset: .proJapan, deepLModelType: .qualityOptimized)
    #expect(deepLJP.resolvedEndpointURL?.absoluteString == "https://api-jp.deepl.com/v2/translate")
    #expect(deepLJP.isValidConfiguration)
    var deepLLatency = deepLJP
    deepLLatency.deepLModelType = .latencyOptimized
    #expect(deepLJP.configurationFingerprint != deepLLatency.configurationFingerprint)
  }

  @Test func targetLanguageAndSkipSourceLanguageRules() {
    #expect(
      TranslationTargetLanguage.effectiveIdentifier(
        configured: "auto", preferredLocalization: "en-US") == "en-US")
    #expect(
      TranslationTargetLanguage.effectiveIdentifier(
        configured: "auto", preferredLocalization: nil) == "zh-Hans")
    #expect(
      TranslationTargetLanguage.effectiveIdentifier(
        configured: "ja", preferredLocalization: "en-US") == "ja")
    #expect(TranslationTargetLanguage.deepLTarget(for: "zh-Hans") == "ZH-HANS")
    #expect(TranslationTargetLanguage.deepLTarget(for: "zh-Hant") == "ZH-HANT")
    #expect(TranslationTargetLanguage.deepLTarget(for: "en") == "EN-US")
    #expect(TranslationTargetLanguage.deepLTarget(for: "en-GB") == "EN-GB")
    #expect(TranslationTargetLanguage.deepLTarget(for: "pt-BR") == "PT-BR")

    let skip = TranslationSkipLanguages(["zh", "en"])
    #expect(skip.shouldSkip(sourceLanguage: "zh-Hans"))
    #expect(skip.shouldSkip(sourceLanguage: "zh-Hant"))
    #expect(skip.shouldSkip(sourceLanguage: "EN-US"))
    #expect(!skip.shouldSkip(sourceLanguage: "ja"))
    #expect(!skip.shouldSkip(sourceLanguage: "und"))
    #expect(!skip.shouldSkip(sourceLanguage: "qme"))
    #expect(TranslationSkipLanguages(storedValue: "en,zh")?.storedValue == "en,zh")
    #expect(TranslationSkipLanguages(storedValue: "invalid_code") == nil)

    // Empty skip list short-circuits before evaluating its autoclosure sourceLanguage argument.
    var evaluated = 0
    func nextSourceLanguage() -> String? {
      evaluated += 1
      return "en"
    }
    let empty = TranslationSkipLanguages()
    let skippedEmpty = empty.shouldSkip(sourceLanguage: nextSourceLanguage())
    #expect(!skippedEmpty)
    #expect(evaluated == 0)
    let skippedNonEmpty = skip.shouldSkip(sourceLanguage: nextSourceLanguage())
    #expect(skippedNonEmpty)
    #expect(evaluated == 1)
  }

  @Test func cloudTranslationVerifiesRenderedLinksAndMentionsAgainstOriginalEntities() {
    let original = TextDocument(
      rawText: "Check https://t.co/ok with @alice #Swift $AAPL",
      textRevision: "rev-1",
      indexUnit: .utf16,
      entities: [
        TextEntity(
          range: TextOffsets(6, 19), kind: .url, textRevision: "rev-1",
          rawURL: "https://t.co/ok", expandedURL: "https://example.test/safe",
          display: "example.test/safe"),
        TextEntity(
          range: TextOffsets(25, 31), kind: .mention, textRevision: "rev-1",
          value: "alice", targetID: "42"),
      ])

    // Cloud output preserves original entities AND contains prompt-injected link/mention/tag.
    let cloud = Translation(
      sourceRevision: "rev-1",
      text:
        "查看 https://t.co/ok 和 @alice #Swift $AAPL 以及注入的 https://evil.test/phish @attacker #spam",
      detectedSource: "en",
      provider: "cloud:11111111-1111-1111-1111-111111111111",
      providerDisplayName: "My OpenAI")

    let rendered = cloud.rendered(original: original)
    let links = rendered.runs.compactMap(\.link).map(\.absoluteString)
    #expect(links.contains("https://example.test/safe"))
    #expect(links.contains { $0.contains("42") || $0.lowercased().contains("alice") })
    #expect(links.contains { $0.lowercased().contains("swift") })
    #expect(links.contains { $0.lowercased().contains("aapl") })
    #expect(!links.contains { $0.contains("evil.test") })
    #expect(!links.contains { $0.lowercased().contains("attacker") })
    #expect(!links.contains { $0.lowercased().contains("spam") })

    // Without original document, cloud translation creates zero interactive links.
    let withoutOriginal = cloud.rendered(original: nil)
    #expect(withoutOriginal.runs.compactMap(\.link).isEmpty)
  }

  @Test func sharedTranslatorPreventsStaleRetryAndClearRaces() async throws {
    actor ControlledSource: PostTranslating {
      var calls = 0
      var firstStarted: CheckedContinuation<Void, Never>?
      var releaseFirst: CheckedContinuation<Void, Never>?

      func waitFirstStarted() async {
        await withCheckedContinuation { firstStarted = $0 }
      }
      func unblockFirst() {
        releaseFirst?.resume()
        releaseFirst = nil
      }

      func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
        -> Translation
      {
        try await translate(request, forceRefresh: false)
      }

      func translate(
        _ request: PostTranslationRequest, forceRefresh: Bool
      ) async throws(PostTranslationError) -> Translation {
        calls += 1
        let attempt = calls
        if attempt == 1 {
          firstStarted?.resume()
          firstStarted = nil
          await withCheckedContinuation { releaseFirst = $0 }
        }
        return Translation(
          sourceRevision: request.textRevision, text: "result-\(attempt)", detectedSource: nil,
          provider: request.providerKey, providerDisplayName: "Cloud")
      }
    }

    let source = ControlledSource()
    let translator = SharedPostTranslator(source: source)
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let req = PostTranslationRequest(
      owner: owner, post: PostIdentity(postID: "p1"), textRevision: "r1", target: "zh-Hans",
      sourceText: "hello", providerKey: "cloud:svc-1", configurationFingerprint: "fp-1")

    // Start first request and pause it in-flight.
    let firstTask = Task { try await translator.translate(req, forceRefresh: false) }
    await source.waitFirstStarted()

    // While first is in-flight, force a fresh retranslate that finishes immediately.
    let second = try await translator.translate(req, forceRefresh: true)
    #expect(second.text == "result-2")

    // Unblock the stale first request; it must NOT overwrite the newer retry in cache.
    await source.unblockFirst()
    await #expect(throws: PostTranslationError.failed) {
      _ = try await firstTask.value
    }

    let cachedAfterRace = try await translator.translate(req, forceRefresh: false)
    #expect(cachedAfterRace.text == "result-2")
    #expect(await source.calls == 2)

    // Clear by service removes cached entries for that service only.
    await translator.clearCache(forProviderKey: "cloud:svc-1")
    let afterClear = try await translator.translate(req, forceRefresh: false)
    #expect(afterClear.text == "result-3")
    #expect(await source.calls == 3)
  }
}

struct XTranslationStreamTests {
  @Test func translatedLinksUseServerEntitiesAndOriginalMappingsAtNewOffsets() throws {
    let data = stream([
      #"{"result":{"text":"😀 See https://t.co/one and https://t.co/two"}}"#,
      #"{"result":{"entities":{"urls":[{"url":"https://t.co/one","expanded_url":"https://example.test/new","display_url":"example.test/new","indices":[0,1]}]}}}"#,
    ])
    let document = try #require(XPostTranslation.decode(data))
    let translation = Translation(
      sourceRevision: "source", text: document.rawText,
      detectedSource: nil, provider: "x", entities: document.entities)
    let original = TextDocument(
      rawText: "Old https://t.co/two", textRevision: "source", indexUnit: .utf16,
      entities: [
        TextEntity(
          range: TextOffsets(4, 20), kind: .url, textRevision: "source",
          rawURL: "https://t.co/two", expandedURL: "https://example.test/original",
          display: "example.test/original")
      ])
    let rendered = translation.rendered(original: original)
    #expect(String(rendered.characters) == "😀 See example.test/new and example.test/original")
    #expect(
      rendered.runs.compactMap(\.link).map(\.absoluteString) == [
        "https://example.test/new", "https://example.test/original",
      ])
    let plain = Translation(
      sourceRevision: "source", text: "See https://example.test/plain", detectedSource: nil,
      provider: "x")
    #expect(
      plain.rendered(original: nil).runs.compactMap(\.link).map(\.absoluteString) == [
        "https://example.test/plain"
      ])
  }
  @Test func unsafeTranslatedEntitiesDoNotCreateUnsafeLinks() throws {
    let document = try #require(
      XPostTranslation.decode(
        stream([
          #"{"result":{"text":"https://t.co/safe"}}"#,
          #"{"result":{"entities":{"urls":[{"url":"https://t.co/safe","expanded_url":"javascript:alert(1)","display_url":"unsafe"}]}}}"#,
        ])))
    let translation = Translation(
      sourceRevision: "source", text: document.rawText,
      detectedSource: nil, provider: "x", entities: document.entities)
    #expect(!translation.rendered(original: nil).runs.contains { $0.link?.scheme == "javascript" })
  }
  private func stream(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }

  /// X answers with pieces of text in order, then entities; the pieces join into the translation.
  @Test func piecesJoinInOrderAndEntitiesEndTheAnswer() {
    let answer = stream([
      #"{"result":{"content_type":"POST","text":"Released "}}"#,
      #"{"result":{"content_type":"POST","text":"today"}}"#,
      #"{"result":{"content_type":"POST","entities":{"hashtags":[{"indices":[0,5],"text":"x"}]}}}"#,
    ])
    #expect(XPostTranslation.decode(answer)?.rawText == "Released today")
    // X was seen ending a complete answer with an error line after the entities.
    let trailing = stream([
      #"{"result":{"content_type":"POST","text":"Done"}}"#,
      #"{"result":{"content_type":"POST","entities":{"urls":[]}}}"#,
      #"{"error":{"code":60,"message":"write() while write is pending"}}"#,
    ])
    #expect(XPostTranslation.decode(trailing)?.rawText == "Done")
  }

  /// Anything that could be a cut-off or unexpected answer is not a translation.
  @Test func cutOffOrUnexpectedAnswersAreNotTranslations() {
    let answers = [
      stream([
        #"{"result":{"content_type":"POST","text":"Half"}}"#,
        #"{"error":{"code":60,"message":"x"}}"#,
      ]),
      stream([#"{"result":{"content_type":"POST","text":"Half"}}"#, #"{"result":"#]),
      stream([#"{"result":{"content_type":"POST","text":"A"}}"#, #"{"other":1}"#]),
      stream([#"{"result":{"content_type":"POST","entities":{}}}"#]),
      stream([#"{"errors":[{"code":88}]}"#]),
      Data(),
    ]
    for answer in answers { #expect(XPostTranslation.decode(answer) == nil) }
  }
}
