import Foundation
import RoostLinks
import RoostTestSupport
import Testing

struct LinkGrammarTests {
  @Test(arguments: [
    "https://x.com.evil.invalid/a/status/1", "https://x.com@evil.invalid/a/status/1",
    "https://reader:password@x.com/a/status/1", "https://x.com:8443/a/status/1",
    "file:///a/status/1", "javascript:alert(1)", "roost://post/1",
    "https://x.com/messages/compose", "https://x.com/i/chat/pin", "https://x.com/i/spaces/create",
    "https://x.com/intent/post",
    "https://x.com/a%2Fb/status/1", "https://x.com/a/status/%0A",
    "https://x.com/a/status/1/photo/0", "https://x.com/a/status/1/unknown/1",
    "https://x.com/search?q=one&q=two", "https://x.com/a/status/1/extra",
    "https://x.com/search?q=", "https://x.com/search?q=%20",
  ])
  func unsupportedOrAmbiguousLinksAreRejected(_ value: String) throws {
    #expect(LinkGrammar.openingURL(for: try #require(URL(string: value))) == nil)
  }

  @Test func trackingIsDiscardedAndMediaPositionIsRetained() throws {
    let source = try #require(URL(string: "https://www.x.com/a/status/123/photo/2?s=20#tracking"))
    #expect(LinkGrammar.openingURL(for: source)?.absoluteString == "roost://post/123/photo/2")
    #expect(
      LinkGrammar.openingURL(for: try #require(URL(string: "https://x.com/ABC_1")))?
        .absoluteString == "roost://user?name=abc_1")
  }

  @Test func sharedOpeningRouteCorpusMatchesSafariActionMapping() throws {
    let corpus = try OpeningRouteCorpus.load()
    #expect(corpus.count >= 40)
    for item in corpus {
      let url = try #require(URL(string: item.url))
      #expect(LinkGrammar.openingURL(for: url)?.absoluteString == item.openingLink)
    }
  }

  @Test func liveOpeningURLFiltersUnavailableLiveSurfacesViaLinkAvailability() throws {
    let post = try #require(URL(string: "https://x.com/reader/status/123"))
    #expect(LinkGrammar.liveOpeningURL(for: post)?.absoluteString == "roost://post/123")
    for unavailable in [
      "https://x.com/messages",
      "https://x.com/i/chat/group-opaque",
      "https://x.com/i/spaces/1vOGwMNP",
      "https://x.com/i/broadcasts/1ZkJzQWP",
    ] {
      let url = try #require(URL(string: unavailable))
      #expect(LinkGrammar.openingURL(for: url) != nil)
      #expect(LinkGrammar.liveOpeningURL(for: url) == nil)
    }
  }
}
