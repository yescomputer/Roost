import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostProtocol

struct UnsentNormalizerTests {
  @Test func draftDatesUseReturnedMetadataAndStayAbsentWhenMissingOrInvalid() throws {
    let file = try #require(
      Bundle.module.url(
        forResource: "draft-dates-synthetic", withExtension: "json",
        subdirectory: "Fixtures/UnsentPosts"))
    let wrapper = try JSONValue.parse(Data(contentsOf: file))
    #expect(wrapper.at(["provenance"]) == .string("synthetic"))
    let values = try UnsentNormalizer.list(#require(wrapper.at(["payload"])), kind: .draft)
    #expect(
      values.map(\.id) == [
        "SYNTHETIC-created", "SYNTHETIC-updated", "SYNTHETIC-missing", "SYNTHETIC-invalid",
      ])
    #expect(values[0].savedAt == Date(timeIntervalSince1970: 978_307_200.125))
    #expect(values[1].savedAt == Date(timeIntervalSince1970: 978_307_260))
    #expect(values[2].savedAt == nil && values[3].savedAt == nil)
    let partial = UnsentPost(id: values[0].id, kind: .draft, content: values[0].content)
    #expect(
      partial.preservingKnownContent(from: values[0]).savedAt
        == Date(timeIntervalSince1970: 978_307_200.125))
  }
  @Test(arguments: [
    "fetchdrafttweets-web",
    "fetchdrafttweets-missing-synthetic",
    "fetchdrafttweets-error-synthetic",
    "createdrafttweet-web",
    "createdrafttweet-missing-synthetic",
    "createdrafttweet-error-synthetic",
    "editdrafttweet-web",
    "editdrafttweet-missing-synthetic",
    "editdrafttweet-error-synthetic",
    "deletedrafttweets-web",
    "deletedrafttweets-missing-synthetic",
    "deletedrafttweets-error-synthetic",
    "deletedrafttweet-web",
    "deletedrafttweet-missing-synthetic",
    "deletedrafttweet-error-synthetic",
    "fetchscheduledtweets-web",
    "fetchscheduledtweets-missing-synthetic",
    "fetchscheduledtweets-error-synthetic",
    "createscheduledtweet-web",
    "createscheduledtweet-missing-synthetic",
    "createscheduledtweet-error-synthetic",
    "editscheduledtweet-web",
    "editscheduledtweet-missing-synthetic",
    "editscheduledtweet-error-synthetic",
    "deletescheduledtweet-web",
    "deletescheduledtweet-missing-synthetic",
    "deletescheduledtweet-error-synthetic",
  ])
  func registeredFixturesAreLoadedAndTheirRootsChecked(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/UnsentPosts"))
    let fixture = try JSONValue.parse(Data(contentsOf: url))
    let response = try #require(fixture.at(["payload", "response"]))
    if name.hasPrefix("fetch") {
      let kind: UnsentKind = name.hasPrefix("fetchdraft") ? .draft : .scheduled
      if name.hasSuffix("web") {
        #expect(try !UnsentNormalizer.list(response, kind: kind).isEmpty)
      } else {
        #expect(throws: (any Error).self) { try UnsentNormalizer.list(response, kind: kind) }
      }
    } else if name.hasSuffix("error-synthetic") {
      #expect(response.at(["errors"])?.arrayValue?.first?.at(["code"]) == .integer(186))
    } else if name.hasSuffix("missing-synthetic") {
      #expect(response.at(["data"]) == .object([:]))
    } else {
      let data = try #require(response.at(["data"])?.objectValue)
      if name.hasPrefix("create") {
        #expect(data["tweet"]?.at(["rest_id"])?.stringValue != nil)
      } else {
        #expect(data.values.contains(.string("Done")))
      }
    }
  }
  private func list(_ items: [JSONValue], kind: UnsentKind = .draft) -> JSONValue {
    let root: JSONValue =
      kind == .draft
      ? .object(["draft_list": .object(["response_data": .array(items)])])
      : .object(["scheduled_tweet_list": .array(items)])
    return .object(["data": .object(["viewer": root])])
  }
  private func row(
    _ id: String, fields: [String: JSONValue]? = nil,
    milliseconds: JSONValue = .integer(1_800_000_000_000), state: JSONValue = .string("Scheduled")
  ) -> JSONValue {
    var body = fields ?? UnsentContent.text("SYNTHETIC body").fields
    body["type"] = .string("PostTweetRequest")
    return .object([
      "rest_id": .string(id), "tweet_create_request": .object(body),
      "scheduling_info": .object(["execute_at": milliseconds, "state": state]),
    ])
  }
  /// A list with a cursor for further rows still lists the rows it carries.
  @Test func aCursorForFurtherRowsDoesNotHideTheRowsReceived() throws {
    let body: JSONValue = .object([
      "data": .object([
        "viewer": .object([
          "draft_list": .object([
            "response_data": .array([row("a")]), "cursor": .string("synthetic-next"),
          ])
        ])
      ])
    ])
    #expect(try UnsentNormalizer.list(body, kind: .draft).map(\.id) == ["a"])
  }
  @Test func emptyListsNeedExactArrayRoots() throws {
    for kind in UnsentKind.allCases {
      #expect(try UnsentNormalizer.list(list([], kind: kind), kind: kind).isEmpty)
    }
    for body: JSONValue in [
      .null, .object([:]), .object(["data": .null]),
      .object(["errors": .array([.object(["code": .integer(186)])])]),
    ] {
      #expect(throws: (any Error).self) { try UnsentNormalizer.list(body, kind: .draft) }
    }
  }
  @Test func opaqueIDsAndConflictingDuplicatesNeverTrapOrCoerce() throws {
    let ids = ["000001", "99999999999999999999999999999999", "SYNTHETIC-alpha"]
    #expect(try UnsentNormalizer.list(list(ids.map { row($0) }), kind: .draft).map(\.id) == ids)
    #expect(try UnsentNormalizer.list(list([row("same"), row("same")]), kind: .draft).count == 1)
    for items in [
      [row("same"), row("same", fields: UnsentContent.text("changed").fields)], [row("")],
      [.object(["rest_id": .integer(1)])],
    ] {
      #expect(throws: (any Error).self) { try UnsentNormalizer.list(list(items), kind: .draft) }
    }
  }
  @Test func millisecondsAreExplicitAndPartialTimeCannotBecomeZero() throws {
    let values = try UnsentNormalizer.list(list([row("a")], kind: .scheduled), kind: .scheduled)
    #expect(values[0].executeAtSeconds == 1_800_000_000)
    #expect(values[0].executeAt == Date(timeIntervalSince1970: 1_800_000_000))
    // Sub-second precision is truncated instead of failing the whole list.
    let precise = try UnsentNormalizer.list(
      list([row("b", milliseconds: .integer(1_800_000_000_999))], kind: .scheduled),
      kind: .scheduled)
    #expect(precise[0].executeAtSeconds == 1_800_000_000)
    for time: JSONValue in [
      .integer(-1), .integer(Int64.max), .string("1800000000000"), .bool(true), .null,
    ] {
      #expect(throws: (any Error).self) {
        try UnsentNormalizer.list(
          list([row("bad", milliseconds: time)], kind: .scheduled), kind: .scheduled)
      }
    }
  }
  @Test func partialContentAndUnknownStateKeepTheirMeaning() throws {
    var fields = UnsentContent.text("").fields
    fields["media_ids"] = .array([.string("SYNTHETIC-media")])
    let media = try UnsentNormalizer.list(list([row("media", fields: fields)]), kind: .draft)[0]
    #expect(media.content.hasMedia && media.content.isRestorable)
    fields.removeValue(forKey: "status")
    let partial = try UnsentNormalizer.list(list([row("partial", fields: fields)]), kind: .draft)[0]
    #expect(
      partial.content.text == nil && !partial.content.isRestorable && partial.content.hasMedia)
    let unknown = try UnsentNormalizer.list(
      list([row("state", state: .string("FutureState"))], kind: .scheduled), kind: .scheduled)[0]
    #expect(unknown.state == .unknown("FutureState"))
  }
  @Test func matchingChecksAllReturnedIntentFields() {
    let content = UnsentContent.text("SYNTHETIC", replyTo: "000123", madeWithAI: true, thread: [])
    #expect(content.isRestorable && content.matches(content))
    for key in content.fields.keys {
      var other = content
      other.fields[key] = .null
      #expect(!content.matches(other))
    }
    var unknown = content
    unknown.fields["unknown_option"] = .bool(true)
    #expect(!unknown.isRestorable)
  }
  @Test func scheduledListsSortByAbsoluteTimeWithStableIDs() throws {
    let value = list(
      [row("b"), row("a"), row("c", milliseconds: .integer(1_700_000_000_000))], kind: .scheduled)
    #expect(try UnsentNormalizer.list(value, kind: .scheduled).map(\.id) == ["c", "a", "b"])
  }
}
