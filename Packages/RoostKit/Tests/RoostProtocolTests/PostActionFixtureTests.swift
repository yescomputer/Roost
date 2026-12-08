import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct PostActionFixtureTests {
  @Test(arguments: [
    "timelinefeedback-success-synthetic", "timelinefeedback-missing-synthetic",
    "timelinefeedback-error-synthetic",
    "muteconversation-success-synthetic", "muteconversation-missing-synthetic",
    "muteconversation-error-synthetic",
    "unmuteconversation-success-synthetic", "unmuteconversation-missing-synthetic",
    "unmuteconversation-error-synthetic",
    "tweetactivityquery-success-synthetic", "tweetactivityquery-missing-synthetic",
    "tweetactivityquery-error-synthetic",
    "account-settings-success-synthetic", "account-settings-missing-synthetic",
    "account-settings-error-synthetic",
  ])
  func registeredFixturesExecuteTheirContract(_ name: String) throws {
    let path = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/PostActions"))
    let fixture = try JSONValue.parse(Data(contentsOf: path))
    let body = try #require(fixture.at(["payload"]))
    let cid = try #require(fixture.at(["contractID"])?.stringValue)
    func parse() throws {
      switch cid {
      case "RWEB-070": try PostActionAcknowledgement.feedback(body)
      case "RWEB-071", "RWEB-072":
        try PostActionAcknowledgement.conversation(body, post: .init(postID: "SYNTHETIC-post"))
      case "RWEB-073":
        let result = try PostAnalytics.decode(body)
        #expect(result.metrics.first?.value == 9)
        #expect(result.metrics.first(where: { $0.name == "DetailExpands" })?.value == nil)
        #expect(result.metrics.first(where: { $0.name == "DetailExpands" })?.display == "—")
        #expect(result.metrics.first(where: { $0.name == "ProfileVisits" })?.display == "—")
        #expect(result.metrics.first(where: { $0.name == "Follows" })?.display == "0")
      case "X-REST-01": #expect(try SensitiveMediaSettings.account(body))
      default: Issue.record("Unexpected contract")
      }
    }
    if name.contains("success") {
      try parse()
    } else {
      #expect(throws: (any Error).self) { try parse() }
    }
  }

  @Test func analyticsRejectsUnreviewedDisplayStringsAndNeverCoercesThemToZero() throws {
    for raw in [JSONValue.string("1.2K"), .string("0"), .number(1.5), .integer(-1), .bool(false)] {
      let payload: JSONValue = .object([
        "tweet_result_by_rest_id": .object([
          "result": .object([
            "datapoints_grid": .array([
              .object(["metric_type": .string("DetailExpands"), "metric_value": raw])
            ])
          ])
        ])
      ])
      #expect(throws: PostActionDecodeError.self) { try PostAnalytics.decode(payload) }
    }
  }
}
