import Foundation
import RoostDomain
import RoostIdentity
import Testing

struct CustomTimelineSourceTests {
  @Test func validatorSanitizesReadOnlyGraphQLCandidatesAndStripsEphemeralCursors() throws {
    let url = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticRead01/ListLatestTweetsTimeline"
          + "?variables=%7B%22count%22%3A20%2C%22listId%22%3A%229988%22%2C%22cursor%22%3A%22DAA-PAGE-2%22%2C%22seenTweetIds%22%3A%5B%221%22%5D%7D"
          + "&features=%7B%22z_flag%22%3Afalse%2C%22a_flag%22%3Atrue%7D"
          + "&utm_source=ignored"))
    let candidate = try CustomTimelineSourceValidator.parseCandidate(method: "GET", url: url)
    #expect(candidate.operationID == "OpSyntheticRead01")
    #expect(candidate.operationName == "ListLatestTweetsTimeline")
    #expect(candidate.variablesJSON == #"{"count":20,"listId":"9988"}"#)
    #expect(candidate.featuresJSON == #"{"a_flag":true,"z_flag":false}"#)
    #expect(candidate.fieldTogglesJSON == nil)
    #expect(candidate.looksLikeTimeline)
    #expect(candidate.parameterSummary.contains("listId=9988"))

    // Empty initial cursor (such as Explore overview's "") is preserved.
    let emptyCursorURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticExplore01/ExplorePage"
          + "?variables=%7B%22cursor%22%3A%22%22%7D"))
    let explore = try CustomTimelineSourceValidator.parseCandidate(
      method: "GET", url: emptyCursorURL)
    #expect(explore.variablesJSON == #"{"cursor":""}"#)
  }

  @Test func validatorRejectsMutationsNonHTTPSForeignHostsAndMalformedParameters() throws {
    // Non-GET methods are rejected.
    let postURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSynthetic01/ListLatestTweetsTimeline?variables=%7B%7D"))
    #expect(throws: CustomTimelineSourceError.unsupportedMethod) {
      try CustomTimelineSourceValidator.parseCandidate(method: "POST", url: postURL)
    }

    // Mutation verbs in operationName are rejected even on GET.
    for forbidden in [
      "CreateTweet", "DeleteBookmark", "FavoriteTweet", "PinTimeline", "EditDraftTweet",
      "MuteList", "BlockAccount", "VotePoll", "UpdatePinnedTimelines",
      "SensitiveMediaSettingsQuery",
    ] {
      let url = try #require(
        URL(string: "https://x.com/i/api/graphql/OpSynthetic01/\(forbidden)?variables=%7B%7D"))
      #expect(throws: CustomTimelineSourceError.writeOperationForbidden) {
        try CustomTimelineSourceValidator.parseCandidate(method: "GET", url: url)
      }
    }

    // Non-HTTPS, foreign hosts, custom ports, and non-GraphQL paths are rejected.
    for invalidURL in [
      "http://x.com/i/api/graphql/OpSynthetic01/SearchTimeline?variables=%7B%7D",
      "https://evil.example/i/api/graphql/OpSynthetic01/SearchTimeline?variables=%7B%7D",
      "https://x.com:8443/i/api/graphql/OpSynthetic01/SearchTimeline?variables=%7B%7D",
      "https://user:pass@x.com/i/api/graphql/OpSynthetic01/SearchTimeline?variables=%7B%7D",
      "https://x.com/i/api/1.1/statuses/home_timeline.json?variables=%7B%7D",
    ] {
      let url = try #require(URL(string: invalidURL))
      #expect(throws: CustomTimelineSourceError.invalidURL) {
        try CustomTimelineSourceValidator.parseCandidate(method: "GET", url: url)
      }
    }

    // Missing or non-object variables are rejected.
    let missingVars = try #require(
      URL(string: "https://x.com/i/api/graphql/OpSynthetic01/SearchTimeline"))
    #expect(throws: CustomTimelineSourceError.missingVariables) {
      try CustomTimelineSourceValidator.parseCandidate(method: "GET", url: missingVars)
    }
    let arrayVars = try #require(
      URL(string: "https://x.com/i/api/graphql/OpSynthetic01/SearchTimeline?variables=%5B1%2C2%5D"))
    #expect(throws: CustomTimelineSourceError.malformedJSONParameter("variables")) {
      try CustomTimelineSourceValidator.parseCandidate(method: "GET", url: arrayVars)
    }
  }

  @Test func customTimelineSupportsLocalPostTypeContentFilters() {
    let query = QueryIdentity(
      account: AccountID(userID: "1001"), timeline: .custom, owner: UUID().uuidString)
    #expect(TimelineContentFilters.supports(query))
  }
}
