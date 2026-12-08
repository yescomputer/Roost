import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostTestSupport
import RoostText
import Testing

struct LinkResolverTests {
  private func resolve(_ value: String) throws -> LinkResolution {
    LinkResolver.resolve(try #require(URL(string: value)))
  }

  @Test func test_PLATFORM_04_sharedOpeningRouteCorpusMatchesAcrossExtensionAndResolver() throws {
    let corpus = try OpeningRouteCorpus.load()
    #expect(corpus.count >= 40)
    for item in corpus {
      let url = try #require(URL(string: item.url))
      let expected = try item.expectedResolution(for: url)
      let actual = LinkResolver.resolve(url)
      #expect(actual == expected)
      if let openingLink = item.openingLink {
        let mapped = try #require(URL(string: openingLink))
        #expect(LinkGrammar.openingURL(for: url) == mapped)
        #expect(LinkResolver.resolve(mapped) == expected)
      }
    }
    #expect(try resolve("roost://notifications") == .tab(.notifications))
  }

  @Test func postMediaAndEntityLinksKeepOpaqueIDsAndUnicodeText() throws {
    let id = "000999999999999999999999999999999999"
    #expect(
      try resolve("https://x.com/name/status/" + id + "/photo/2")
        == .route(.post(PostIdentity(postID: id), media: .photo(1))))
    #expect(
      try resolve("https://twitter.com/i/web/status/" + id)
        == .route(.post(PostIdentity(postID: id))))
    #expect(try resolve("https://x.com/i/lists/list-opaque") == .route(.list("list-opaque")))
    #expect(
      try resolve("https://x.com/i/communities/community-opaque")
        == .route(.community("community-opaque")))
    #expect(
      LinkResolver.resolve(try #require(TextTarget.user(id: "000123", name: "Name").url))
        == .route(.user(.id(UserIdentity(userID: "000123")))))
    #expect(
      LinkResolver.resolve(try #require(TextTarget.hashtag("中文话题").url))
        == .route(.search(query: "#中文话题", filter: nil)))
    #expect(
      LinkResolver.resolve(try #require(TextTarget.cashtag("ABC").url))
        == .route(.search(query: "$ABC", filter: nil)))
    #expect(
      try resolve("https://x.com/search?q=%23Swift%20lang%3Aen&f=live")
        == .route(.search(query: "#Swift lang:en", filter: "live")))
  }

  @Test func unknownHostsAndPathsStayExternalAndAmbiguousNativeLinksDoNothing() throws {
    for raw in [
      "https://example.invalid/name/status/123", "https://example.invalid/path%2Fsegment",
      "https://x.com.evil.invalid/name/status/123",
      "https://x.com/i/flow/login", "https://x.com/search?q=a&q=b",
      "https://x.com:8443/name/status/123",
    ] {
      let url = try #require(URL(string: raw))
      #expect(LinkResolver.resolve(url) == .externalWeb(url))
    }
    for raw in [
      "javascript:alert(1)", "file:///tmp/private", "roost://user?id=1&id=2", "roost://post",
      "roost://post/one?id=two",
      "https://user:pass@x.com/name/status/1", "roost://unknown?command=delete",
      "https://x.com/i/chat/a%2Fb",
    ] {
      #expect(try resolve(raw) == .unsupported)
    }
    #expect(
      try resolve("https://mobile.twitter.com/Some_Name") == .route(.user(.username("some_name"))))
  }

  @Test func canonicalPostAndSpaceLinksResolveBackToTheSameOpaqueRoute() throws {
    let id = PostIdentity(postID: "90071992547409931234")
    let named = try #require(CanonicalLink.post(id, username: "reader"))
    #expect(named.absoluteString == "https://x.com/reader/status/90071992547409931234")
    #expect(LinkResolver.resolve(named) == .route(.post(id)))
    let anonymous = try #require(CanonicalLink.post(id, username: nil))
    #expect(anonymous.absoluteString == "https://x.com/i/status/90071992547409931234")
    // A username that cannot lead back to the post still leaves the post shareable.
    for username in ["bad/name", "sixteen_letters_", ""] {
      #expect(CanonicalLink.post(id, username: username) == anonymous)
    }
    #expect(CanonicalLink.post(PostIdentity(postID: "a/b"), username: "reader") == nil)

    let spaceURL = try #require(CanonicalLink.space("1vOGwMNP"))
    #expect(LinkResolver.resolve(spaceURL) == .route(.space("1vOGwMNP")))
    let broadcastURL = try #require(CanonicalLink.broadcast("1ZkJzQWP"))
    #expect(LinkResolver.resolve(broadcastURL) == .route(.broadcast("1ZkJzQWP")))
  }
}
