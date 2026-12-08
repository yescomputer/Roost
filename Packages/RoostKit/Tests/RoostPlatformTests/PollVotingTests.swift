import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct PollVotingTests {
  private func poll(count: Int) -> PostPoll {
    PostPoll(
      id: "card://synthetic-images",
      choices: (1...count).reversed().map {
        .init(
          id: "choice\($0)", label: "Option \($0)", votes: 0,
          image: .init(
            url: URL(string: "https://example.invalid/\($0).png")!, width: 160, height: 160,
            alt: nil))
      }, endsAt: Date().addingTimeInterval(3600), countsAreFinal: false,
      name: "1906814671912599552:poll_choice_images", api: "capi://passthrough/1",
      selectionIsValid: true)
  }

  @Test func absenceOfReviewedImageProfileCannotFallBackToText() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let textRecord = try #require(EndpointRegistry.bundled.reviewed(.xCard01Web1))
    let catalog = ReviewedPollVoteCatalog(reviewedRecords: [textRecord])
    #expect(try catalog.profile(browser: browser, poll: poll(count: 4)) == nil)
    #expect(try catalog.profile(browser: browser) != nil)
  }

  @Test func imageProfileUsesExactFiveFieldsAndNeverReplays() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    for count in 2...4 {
      let value = poll(count: count)
      let profile = try #require(
        try ReviewedPollVoteCatalog().profile(browser: browser, poll: value))
      #expect(profile.endpoint.baseURL.absoluteString == "https://caps.x.com/v2/capi/passthrough/1")
      #expect(profile.endpoint.retry.maximumAttempts == 1)
      #expect(profile.endpoint.redirects.maximumHops == 0)
      let body = try profile.body(.init("choice\(count)"), value, .init(postID: "synthetic-post"))
      let text = try #require(String(data: body, encoding: .utf8))
      let decoded = Dictionary(
        uniqueKeysWithValues: text.components(separatedBy: "&").map {
          let pair = $0.components(separatedBy: "=")
          return (pair[0].removingPercentEncoding!, pair[1].removingPercentEncoding!)
        })
      #expect(
        decoded == [
          "twitter:string:card_uri": value.id,
          "twitter:long:original_tweet_id": "synthetic-post",
          "twitter:string:response_card_name": "1906814671912599552:poll_choice_images",
          "twitter:string:cards_platform": "Web-12",
          "twitter:string:selected_choice": String(count),
        ])
      #expect(throws: PollVoteError.unavailable) {
        try profile.body(
          .init("choice1"), value.selecting("choice2"), .init(postID: "synthetic-post"))
      }
      let textProfile = try #require(try ReviewedPollVoteCatalog().profile(browser: browser))
      #expect(throws: PollVoteError.unavailable) {
        try textProfile.body(.init("choice1"), value, .init(postID: "synthetic-post"))
      }
    }
  }
}
