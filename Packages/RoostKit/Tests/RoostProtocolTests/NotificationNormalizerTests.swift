import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// Synthetic nonempty notifications from the snapshot's TimelineNotificationFragment and
/// TimelineRichTextEntity. These do not prove the live web endpoint's nonempty shape.
struct NotificationNormalizerTests {
  @Test func currentAndLegacyFixturesKeepPartialNotificationsAndPreferNewFields() async throws {
    let file = try #require(
      Bundle.module.url(
        forResource: "current-shapes-synthetic",
        withExtension: "json", subdirectory: "Fixtures/RWEB-008"))
    let wrapper = try JSONValue.parse(Data(contentsOf: file))
    #expect(wrapper.at(["provenance"])?.stringValue == "synthetic")
    for item in try #require(wrapper.at(["payload"])?.arrayValue) {
      let batch = try await normalize(
        item.at(["rich_message"]), metadata: try #require(item.objectValue))
      let value = try notification(batch)
      switch value.id {
      case "new":
        #expect(value.icon == "recommendation_icon")
        #expect(value.createdAt == Date(timeIntervalSince1970: 978_307_200.125))
        #expect(value.targets.compactMap(\.identity) == [PostIdentity(postID: "SYNTHETIC-target")])
        #expect(value.actors == [UserIdentity(userID: "SYNTHETIC-actor")])
      case "system":
        #expect(value.icon == "report_icon" && value.actors == [] && value.targets.isEmpty)
        #expect(value.message?.rawText == "Synthetic account safety message")
        #expect(value.url?.absoluteString == "https://example.test/safety")
        #expect(value.createdAt == Date(timeIntervalSince1970: 978_307_200))
      case "unknown":
        #expect(value.targets.isEmpty && value.message?.rawText == "Synthetic unknown target")
        #expect(batch.issues.map(\.reason) == [.unknownType])
      case "result", "legacy":
        #expect(value.targets.compactMap(\.identity) == [PostIdentity(postID: "SYNTHETIC-target")])
        #expect(value.createdAt == Date(timeIntervalSince1970: 1_760_000_000))
      default: Issue.record("Unexpected synthetic fixture")
      }
      if value.id != "unknown" { #expect(batch.issues.isEmpty) }
    }
  }
  @Test func unsafeNotificationURLCannotBecomeAnExternalLink() async throws {
    let value = try notification(
      await normalize(
        message("Synthetic system", entities: []),
        metadata: ["notification_url": .object(["url": .string("javascript:alert(1)")])]))
    #expect(value.url == nil)
  }
  @Test func richMessageKeepsAllDeclaredReferenceKinds() async throws {
    let references: [JSONValue] = [
      .object([
        "__typename": .string("TimelineRichTextUser"),
        "user_results": .object(["rest_id": .string("opaque-user")]),
      ]),
      .object([
        "__typename": .string("TimelineRichTextMention"), "screen_name": .string("reader"),
        "user_results": .object(["rest_id": .string("90071992547409931234")]),
      ]),
      .object(["__typename": .string("TimelineRichTextHashtag"), "text": .string("Swift")]),
      .object(["__typename": .string("TimelineRichTextCashtag"), "text": .string("AAPL")]),
      .object([
        "__typename": .string("TimelineUrl"), "url": .string("https://example.test/article"),
      ]),
      .object([
        "__typename": .string("TimelineRichTextList"), "id": .string("opaque-list"),
        "url": .string("https://x.com/i/lists/123"),
      ]),
    ]
    let text = "Reader @reader #Swift $AAPL article list"
    let ranges = [(0, 6), (7, 14), (15, 21), (22, 27), (28, 35), (36, 40)]
    let items = zip(references, ranges).map { entity($0.0, start: $0.1.0, end: $0.1.1) }
    let batch = try await normalize(message(text, entities: items))
    let notification = try notification(batch)
    let document = try #require(notification.message)
    #expect(document.rawText == text)
    #expect(document.indexUnit == .unicodeScalar)
    #expect(document.entities.map(\.kind) == [.mention, .mention, .hashtag, .cashtag, .url, .url])
    let rendered = TextRenderer.render(document, recognizeEntities: false)
    #expect(rendered.text == text)
    #expect(
      rendered.runs.map(\.target) == [
        .user(id: "opaque-user", name: ""), .user(id: "90071992547409931234", name: "reader"),
        .hashtag("Swift"), .cashtag("AAPL"),
        .url(try #require(URL(string: "https://example.test/article"))),
        .url(try #require(URL(string: "https://x.com/i/lists/123"))),
      ])
    #expect(rendered.issues.isEmpty)
    #expect(batch.issues.isEmpty)
  }

  @Test(arguments: [TextIndexUnit.unicodeScalar, .utf16])
  func richMessageUsesItsProfilesCoordinates(_ unit: TextIndexUnit) async throws {
    let start = unit == .unicodeScalar ? 2 : 3
    let reference: JSONValue = .object([
      "__typename": .string("TimelineRichTextUser"),
      "user_results": .object(["rest_id": .string("opaque-user")]),
    ])
    let batch = try await normalize(
      message("😀 Reader", entities: [entity(reference, start: start, end: start + 6)]), unit: unit)
    let document = try #require(try notification(batch).message)
    let rendered = TextRenderer.render(document, recognizeEntities: false)
    #expect(rendered.runs.first?.utf16Range == TextOffsets(3, 9))
    #expect(rendered.issues.isEmpty)
  }

  @Test func unsafeLinksAndInvalidRangesNeverBecomeInteractive() async throws {
    let unsafe: JSONValue = .object([
      "__typename": .string("TimelineUrl"), "url": .string("javascript:alert(1)"),
    ])
    let safe: JSONValue = .object([
      "__typename": .string("TimelineUrl"), "url": .string("https://example.test"),
    ])
    let batch = try await normalize(
      message(
        "Plain text",
        entities: [entity(unsafe, start: 0, end: 5), entity(safe, start: -1, end: 500)]))
    let document = try #require(try notification(batch).message)
    let rendered = TextRenderer.render(document, recognizeEntities: false)
    #expect(rendered.text == "Plain text")
    #expect(rendered.runs.isEmpty)
    #expect(Set(rendered.issues.map(\.reason)) == [.invalidURL, .invalidRange])
  }

  @Test func unsupportedReferencesAndFormatsAreLocalDiagnostics() async throws {
    let unknown = entity(.object(["__typename": .string("FutureReference")]), start: 0, end: 6)
    var formatted = try #require(
      entity(
        .object([
          "__typename": .string("TimelineUrl"), "url": .string("https://example.test"),
        ]), start: 0, end: 6
      ).objectValue)
    formatted["format"] = .string("UnreviewedFormat")
    let missingUser = entity(
      .object(["__typename": .string("TimelineRichTextUser")]), start: 0, end: 6)
    let batch = try await normalize(
      message("Reader", entities: [unknown, .object(formatted), missingUser, .string("broken")]))
    let document = try #require(try notification(batch).message)
    #expect(document.rawText == "Reader")
    #expect(document.entities.count == 1)
    #expect(document.entities.first?.kind == .url)
    #expect(batch.issues.filter { $0.reason == .unknownType }.count == 2)
    #expect(batch.issues.contains { $0.reason == .missingIdentity })
    #expect(batch.issues.contains { $0.reason == .invalidItem })
  }

  @Test func malformedAndMissingMessagesKeepTheNotificationAndTargets() async throws {
    for raw: JSONValue? in [nil, .null, .string("broken"), .object(["text": .integer(5)])] {
      let batch = try await normalize(raw)
      let value = try notification(batch)
      #expect(value.id == "notification-opaque")
      #expect(value.message == nil)
      #expect(value.targets.first?.identity == PostIdentity(postID: "opaque-target"))
      #expect(batch.entities.posts.count == 1)
      #expect(batch.issues.isEmpty == (raw == nil || raw == .null))
    }
    let malformedEntities: JSONValue = .object([
      "text": .string("Still readable"), "entities": .object([:]),
    ])
    let batch = try await normalize(malformedEntities)
    #expect(try notification(batch).message?.rawText == "Still readable")
    #expect(batch.issues.contains { $0.path.last == "entities" && $0.reason == .invalidItem })
  }

  @Test func richMessageEntityBudgetIsBoundedWithoutLosingTheMessage() async throws {
    let ref: JSONValue = .object([
      "__typename": .string("TimelineUrl"), "url": .string("https://example.test"),
    ])
    let items = (0..<50).map { _ in entity(ref, start: 0, end: 6) }
    let batch = try await normalize(message("Reader", entities: items), maximumEntries: 2)
    let document = try #require(try notification(batch).message)
    #expect(document.rawText == "Reader")
    #expect(document.entities.count == 2)
    #expect(batch.issues.filter { $0.reason == .budgetExceeded }.count == 1)
  }

  /// X's web notifications spell the offsets fromIndex / toIndex; a bold name has no reference.
  @Test func webCamelCaseOffsetsKeepLinksAndReadFormattingWithoutInvalidItems() async throws {
    let link: JSONValue = .object([
      "fromIndex": .integer(7), "toIndex": .integer(11),
      "ref": .object(["__typename": .string("TimelineUrl"), "url": .string("https://x.test")]),
    ])
    let bold: JSONValue = .object([
      "fromIndex": .integer(0), "toIndex": .integer(6), "format": .string("Strong"),
    ])
    let batch = try await normalize(message("Reader link", entities: [bold, link]))
    let document = try #require(try notification(batch).message)
    #expect(document.entities.map(\.kind) == [.url])
    #expect(!batch.issues.contains { $0.reason == .invalidItem })
  }

  private func entity(_ reference: JSONValue, start: Int, end: Int) -> JSONValue {
    .object([
      "from_index": .integer(Int64(start)), "to_index": .integer(Int64(end)), "ref": reference,
    ])
  }

  @Test(arguments: [JSONValue.string("1760000000000"), .integer(1_760_000_000_000), .null])
  func declaredTimestampAndTemplateActorsArePreservedWithoutInferringFromIdentity(
    _ timestamp: JSONValue
  ) async throws {
    let actor: JSONValue = .object([
      "result": .object([
        "__typename": .string("User"), "rest_id": .string("actor-opaque"),
        "legacy": .object([
          "name": .string("Reader"), "screen_name": .string("reader"),
          "profile_image_url_https": .string("https://example.invalid/avatar.png"),
        ]),
      ])
    ])
    let batch = try await normalize(
      message("Reader liked your post", entities: []),
      metadata: [
        "timestamp_ms": timestamp,
        "template": .object([
          "from_users": .array([.object(["user_results": actor]), .object(["user_results": actor])])
        ]),
      ])
    let row = try notification(batch)
    #expect(row.actors == [UserIdentity(userID: "actor-opaque")])
    #expect(batch.entities.users.first?.name == .value("Reader"))
    #expect(
      row.createdAt == (timestamp == .null ? nil : Date(timeIntervalSince1970: 1_760_000_000)))
    let absent = try notification(await normalize(message("Plain", entities: [])))
    #expect(absent.actors == nil && absent.createdAt == nil)
  }
  @Test(arguments: [
    JSONValue.string("1e12"), .string("1000.0"), .string(""), .string("garbage"), .integer(-1),
    .integer(Int64.max),
  ])
  func malformedTimesStayUnknownAndKeepTheNotification(_ timestamp: JSONValue) async throws {
    let batch = try await normalize(
      message("Notification stays", entities: []), metadata: ["timestamp_ms": timestamp])
    #expect(try notification(batch).createdAt == nil)
    #expect(batch.issues.contains { $0.reason == .invalidItem })
  }

  private func message(_ text: String, entities: [JSONValue]) -> JSONValue {
    .object(["text": .string(text), "entities": .array(entities)])
  }

  private func notification(_ batch: NormalizedBatch) throws -> TimelineNotification {
    let instruction = try #require(batch.patch.instructions.first)
    guard case .add(let entries) = instruction,
      case .item(.notification(let notification)) = entries.first?.content
    else { throw NotificationFixtureError.missingNotification }
    return notification
  }

  private func normalize(
    _ message: JSONValue?, unit: TextIndexUnit = .unicodeScalar, maximumEntries: Int = 10_000,
    metadata: [String: JSONValue] = [:]
  ) async throws -> NormalizedBatch {
    var item: [String: JSONValue] = [
      "__typename": .string("TimelineNotification"), "id": .string("notification-opaque"),
      "icon": .string("heart"),
      "target_tweets_results": .array([
        .object([
          "result": .object([
            "__typename": .string("Tweet"), "rest_id": .string("opaque-target"),
            "legacy": .object(["full_text": .string("Target")]),
          ])
        ])
      ]),
    ]
    item["rich_message"] = message
    item.merge(metadata) { _, newest in newest }
    let response: JSONValue = .object([
      "instructions": .array([
        .object([
          "type": .string("TimelineAddEntries"),
          "entries": .array([
            .object([
              "entryId": .string("notification-entry"), "sortIndex": .string("opaque-sort"),
              "content": .object([
                "entryType": .string("TimelineTimelineItem"), "itemContent": .object(item),
              ]),
            ])
          ]),
        ])
      ])
    ])
    return try await TimelineNormalizer.normalize(
      response,
      profile: NormalizationProfile(
        name: "synthetic-notifications", version: 1, timelinePath: [], indexUnit: unit,
        maximumEntries: maximumEntries),
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "synthetic-reader"), timeline: .notifications),
        direction: .refresh, responseRevision: "synthetic-notification"))
  }
}

private enum NotificationFixtureError: Error { case missingNotification }
