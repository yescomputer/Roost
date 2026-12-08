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

  /// Translation is X's alone (D9): no setting chooses another service.
  @Test func noPreferenceChoosesATranslationService() {
    #expect(!PreferenceKey.allCases.map(\.rawValue).contains("translationService"))
    #expect(!PreferenceKey.allCases.map(\.rawValue).contains("deepL"))
    #expect(!PreferenceKey.allCases.map(\.rawValue).contains("chatProvider"))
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
