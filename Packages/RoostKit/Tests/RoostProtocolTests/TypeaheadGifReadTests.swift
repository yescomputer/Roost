import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostProtocol

/// CE-13b reads: the server typeahead, X's own GIF search, and the tagged-photo / Post Video
/// media fields. Every case loads a named fixture, so the contract registry can prove the file
/// is used.
struct TypeaheadGifReadTests {
  @Test func suggestionsKeepOnlySafeSuppliedAvatars() throws {
    let response: JSONValue = .object([
      "users": .array([
        .object([
          "id_str": .string("SYNTHETIC-person"), "screen_name": .string("SyntheticUser"),
          "profile_image_url_https": .string("https://example.invalid/avatar.jpg"),
        ]),
        .object([
          "id_str": .string("SYNTHETIC-other"), "screen_name": .string("OtherUser"),
          "profile_image_url_https": .string("http://example.invalid/avatar.jpg"),
        ]),
      ])
    ])
    let users = try TypeaheadNormalizer.decode(response, context: .searchBox, query: "Synthetic")
      .users
    #expect(users.first?.avatarURL?.absoluteString == "https://example.invalid/avatar.jpg")
    #expect(users.last?.avatarURL == nil)
  }
  private static func ackMedia(_ fixture: JSONValue) -> JSONValue? {
    fixture.at([
      "payload", "response", "data", "create_tweet", "tweet_results", "result", "legacy",
      "extended_entities", "media",
    ])?.arrayValue?.first
  }

  private static func fixture(_ folder: String, _ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/\(folder)"))
    return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
  }

  @Test(arguments: [
    "typeahead-mention-web", "typeahead-hashtag-web", "typeahead-search-web",
    "typeahead-tagging-web", "typeahead-users-synthetic", "typeahead-empty-synthetic",
    "typeahead-error-synthetic", "typeahead-malformed-synthetic",
  ])
  func typeaheadFixturesAreLoadable(_ name: String) throws {
    let fixture = try Self.fixture("Typeahead", name)
    #expect(fixture.at(["contractID"]) == .string("X-REST-24"))
    #expect(fixture.at(["payload", "response"]) != nil)
  }

  @Test func mentionResultsBecomeUsersWithTheirOwnTaggingState() throws {
    let fixture = try Self.fixture("Typeahead", "typeahead-users-synthetic")
    let results = try TypeaheadNormalizer.decode(
      try #require(fixture.at(["payload", "response"])), context: .mention, query: "roost")
    #expect(results.users.map(\.username) == ["roost_bird", "RoostArchive"])
    #expect(results.users.map(\.mediaTagging) == [true, false])
    #expect(results.topics.isEmpty)
    #expect(results.query == "roost")
  }

  @Test func redactedMentionAnswerProvesOnlyTheShape() throws {
    let fixture = try Self.fixture("Typeahead", "typeahead-mention-web")
    let results = try TypeaheadNormalizer.decode(
      try #require(fixture.at(["payload", "response"])), context: .mention, query: "x")
    // The redacted capture keeps structure only, so every entry is unreadable and none may be
    // shown as a person: the decoder never invents one.
    #expect(results.users.isEmpty)
    #expect(results.topics.isEmpty)
    #expect(fixture.at(["payload", "request", "query", "src"]) == .string("compose"))
  }

  @Test func hashtagAnswerStaysTopicsAndACashTagIsNotAUser() throws {
    let fixture = try Self.fixture("Typeahead", "typeahead-malformed-synthetic")
    let results = try TypeaheadNormalizer.decode(
      try #require(fixture.at(["payload", "response"])), context: .hashtag, query: "#ro")
    #expect(results.topics.map(\.topic) == ["#Roost"])
    #expect(results.users.isEmpty, "an unreadable user row must not become a candidate")
  }

  @Test func emptyAndErrorAnswersAreUsableAndUnusable() throws {
    let empty = try Self.fixture("Typeahead", "typeahead-empty-synthetic")
    let results = try TypeaheadNormalizer.decode(
      try #require(empty.at(["payload", "response"])), context: .searchBox, query: "zzzqqq")
    #expect(results.isEmpty)
    let error = try Self.fixture("Typeahead", "typeahead-error-synthetic")
    #expect(throws: TypeaheadDecodingError.unusable) {
      try TypeaheadNormalizer.decode(
        try #require(error.at(["payload", "response"])), context: .mention, query: "roost")
    }
  }

  @Test func entryPointQueryRulesMatchTheObservation() {
    #expect(TypeaheadContext.mention.query(for: "@roost") == "roost")
    #expect(TypeaheadContext.mention.query(for: "roost") == nil)
    #expect(TypeaheadContext.hashtag.query(for: "#coffee") == "#coffee")
    #expect(TypeaheadContext.hashtag.query(for: "coffee") == nil)
    #expect(TypeaheadContext.searchBox.query(for: "climate") == "climate")
    #expect(TypeaheadContext.photoTagging.query(for: "@XDev") == "XDev")
    #expect(TypeaheadContext.searchBox.query(for: "   ") == nil)
    #expect(TypeaheadContext.searchBox.query(for: String(repeating: "a", count: 65)) == nil)
    let parameters = TypeaheadContext.photoTagging.parameters
    #expect(parameters.source == "compose_media_tagging")
    #expect(parameters.resultType == "users")
    #expect(parameters.sendsContextText == false)
    #expect(
      TypeaheadContext.searchBox.parameters.resultType == "cashtags,events,users,topics,lists")
  }

  @Test(arguments: [
    "gif-category-trending-web", "gif-category-synthetic", "gif-category-empty-synthetic",
    "gif-category-error-synthetic",
  ])
  func gifCategoryFixturesAreLoadable(_ name: String) throws {
    let fixture = try Self.fixture("GifSearch", name)
    #expect(fixture.at(["contractID"]) == .string("RWEB-061"))
  }

  @Test(arguments: [
    "gif-search-first-web", "gif-search-second-synthetic", "gif-search-empty-synthetic",
    "gif-search-error-synthetic",
  ])
  func gifSearchFixturesAreLoadable(_ name: String) throws {
    let fixture = try Self.fixture("GifSearch", name)
    #expect(fixture.at(["contractID"]) == .string("RWEB-062"))
  }

  @Test func categoryPageKeepsOnlyReviewedProviderAndHosts() throws {
    let fixture = try Self.fixture("GifSearch", "gif-category-synthetic")
    let page = try GifCatalogNormalizer.category(
      try #require(fixture.at(["payload", "response"])), category: .trending)
    #expect(page.items.map(\.assetID) == ["alpha", "beta"])
    #expect(page.items.allSatisfy { $0.provider == .giphy })
    #expect(page.items.allSatisfy { GifMediaURL.hosts.contains($0.sourceURL.host ?? "") })
    #expect(page.nextCursor == nil)
  }

  @Test func searchPagesCarryAnOpaqueCursorAndEndWithoutOne() throws {
    let second = try Self.fixture("GifSearch", "gif-search-second-synthetic")
    let page = try GifCatalogNormalizer.search(try #require(second.at(["payload", "response"])))
    #expect(page.items.map(\.assetID) == ["gamma"])
    #expect(page.nextCursor == "go100c50")
    let empty = try Self.fixture("GifSearch", "gif-search-empty-synthetic")
    let last = try GifCatalogNormalizer.search(try #require(empty.at(["payload", "response"])))
    #expect(last.items.isEmpty && last.nextCursor == nil)
    let error = try Self.fixture("GifSearch", "gif-search-error-synthetic")
    #expect(throws: GifDecodingError.unusable) {
      try GifCatalogNormalizer.search(try #require(error.at(["payload", "response"])))
    }
  }

  @Test func onlyReviewedGiphyMediaHostsAreAccepted() {
    for host in ["media0.giphy.com", "media3.giphy.com"] {
      #expect(GifMediaURL.parse("https://\(host)/media/v1/x/giphy.gif") != nil)
    }
    for raw in [
      "http://media3.giphy.com/media/v1/x/giphy.gif",
      "https://media3.giphy.com.evil.example/giphy.gif",
      "https://user@media3.giphy.com/giphy.gif",
      "https://media3.giphy.com:8443/giphy.gif",
      "https://media3.giphy.com@169.254.1.1/giphy.gif",
      "https://giphy.com/giphy.gif",
      "https://127.0.0.1/giphy.gif",
      "https://media3.giphy.com/media/v1/x/giphy.gif#fragment",
    ] {
      #expect(GifMediaURL.parse(raw) == nil, "refused \(raw)")
    }
  }

  @Test(arguments: [
    "gif-source-init-web", "gif-source-init-synthetic", "gif-source-init-missing-synthetic",
    "gif-source-init-error-synthetic",
  ])
  func gifUploadFixturesAreLoadable(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/MediaUpload"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("X-MEDIA-01"))
  }

  @Test func sourceUploadInitCarriesTheGifCategoryAndTheProviderAddress() throws {
    let fixture = try Self.fixture("MediaUpload", "gif-source-init-web")
    let query = try #require(fixture.at(["payload", "request", "query"]))
    #expect(query.at(["command"]) == .string("INIT"))
    #expect(query.at(["media_category"]) == .string("tweet_gif"))
    #expect(query.at(["media_type"]) == .string("image/gif"))
    #expect(query.at(["source_url"]) != nil)
    #expect(query.at(["total_bytes"]) == nil, "a server-pulled GIF sends no byte count")
  }

  @Test(arguments: [
    "gif-metadata-origin-web", "gif-metadata-origin-synthetic",
    "gif-metadata-missing-synthetic", "gif-metadata-error-synthetic",
  ])
  func gifMetadataFixturesAreLoadable(_ name: String) throws {
    let fixture = try Self.fixture("PhotoAlt", name)
    #expect(fixture.at(["contractID"]) == .string("X-MEDIA-02"))
  }

  @Test func gifMetadataKeepsTheProviderOriginAndTheAltText() throws {
    let fixture = try Self.fixture("PhotoAlt", "gif-metadata-origin-web")
    let body = try #require(fixture.at(["payload", "request", "body"]))
    #expect(body.at(["found_media_origin", "provider"]) == .string("giphy"))
    #expect(body.at(["found_media_origin", "id"])?.stringValue != nil)
    #expect(body.at(["alt_text", "text"]) != nil)
    #expect(body.at(["allow_download_status"]) == nil, "the GIF request carried no download flag")
  }

  @Test(arguments: [
    "create-tagged-photo-web", "create-tagged-photo-synthetic", "create-post-video-synthetic",
    "create-tagged-rejected-synthetic",
  ])
  func creationFixturesForNewIntentsAreLoadable(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/CreateTweetOptions"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("XGQL-317"))
  }

  @Test func taggedPhotoUsesUserIDStringsAndReadsBackAsTags() throws {
    let fixture = try Self.fixture("CreateTweetOptions", "create-tagged-photo-synthetic")
    let media = try #require(
      fixture.at(["payload", "request", "variables", "media", "media_entities"])?.arrayValue?[0])
    #expect(media.at(["tagged_users"]) == .array([.string("1001"), .string("1002")]))
    let ackMedia = try #require(Self.ackMedia(fixture))
    let tags = try #require(NormalizationState.taggedUsers(ackMedia))
    #expect(tags.map(\.user.userID) == ["1001", "1002"])
    #expect(tags.map(\.username) == ["roost_bird", "RoostArchive"])
    #expect(NormalizationState.sourceVideo(ackMedia) == nil)
  }

  @Test func postVideoReadsItsSourcePostAndAuthor() throws {
    let fixture = try Self.fixture("CreateTweetOptions", "create-post-video-synthetic")
    let ackMedia = try #require(Self.ackMedia(fixture))
    let source = try #require(NormalizationState.sourceVideo(ackMedia))
    #expect(source.post.postID == "SYNTHETIC-SOURCE")
    #expect(source.author.userID == "SYNTHETIC-SOURCE-AUTHOR")
    #expect(source.username == "source_author")
    #expect(NormalizationState.taggedUsers(ackMedia) == nil)
  }

  @Test func partialMediaObjectLeavesTagsAndSourceUnknown() throws {
    let media = try JSONDecoder().decode(
      JSONValue.self, from: Data(#"{"id_str":"1","type":"photo"}"#.utf8))
    #expect(NormalizationState.taggedUsers(media) == nil)
    #expect(NormalizationState.sourceVideo(media) == nil)
    let emptyTags = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(#"{"id_str":"1","type":"photo","features":{"all":{"tags":[]}}}"#.utf8))
    #expect(NormalizationState.taggedUsers(emptyTags) == [])
  }

  /// The same person repeated in one answer keeps the stricter eligibility, whatever order.
  @Test func repeatedUserKeepsTheMostRestrictiveTaggingState() throws {
    let ids = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"""
        {"users":[
          {"id_str":"1","screen_name":"same","can_media_tag":true},
          {"id_str":"1","screen_name":"same","can_media_tag":false}
        ]}
        """#.utf8))
    let forward = try TypeaheadNormalizer.decode(ids, context: .photoTagging, query: "same")
    #expect(forward.users.count == 1 && forward.users[0].mediaTagging == false)
    let reversed = try TypeaheadNormalizer.decode(
      try JSONDecoder().decode(
        JSONValue.self,
        from: Data(
          #"""
          {"users":[
            {"id_str":"1","screen_name":"same","can_media_tag":false},
            {"id_str":"1","screen_name":"same","can_media_tag":true}
          ]}
          """#.utf8)),
      context: .photoTagging, query: "same")
    #expect(reversed.users.count == 1 && reversed.users[0].mediaTagging == false)
    let unstated = try TypeaheadNormalizer.decode(
      try JSONDecoder().decode(
        JSONValue.self,
        from: Data(
          #"""
          {"users":[
            {"id_str":"1","screen_name":"same","can_media_tag":true},
            {"id_str":"1","screen_name":"same"}
          ]}
          """#.utf8)),
      context: .photoTagging, query: "same")
    // An unstated flag never clears a stated one; only a refusal can.
    #expect(unstated.users.count == 1 && unstated.users[0].mediaTagging == true)
  }

  /// A partial row that carries an explicit refusal counts even without a handle.
  @Test func partialRowStillContributesARefusal() throws {
    let first = try #require(
      TypeaheadUser(
        id: UserIdentity(userID: "1"), name: "Same", username: "same", mediaTagging: true))
    let rows = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"""
        {"users":[
          {"id_str":"1","screen_name":"same","can_media_tag":true},
          {"id_str":"1","can_media_tag":false}
        ]}
        """#.utf8))
    let merged = try TypeaheadNormalizer.decode(rows, context: .photoTagging, query: "same")
    try #require(merged.users.count == 1)
    #expect(merged.users[0].mediaTagging == false)
    // The same holds with the partial row first.
    let reversed = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"""
        {"users":[
          {"id_str":"1","can_media_tag":false},
          {"id_str":"1","screen_name":"same","can_media_tag":true}
        ]}
        """#.utf8))
    let mergedReversed = try TypeaheadNormalizer.decode(
      reversed, context: .photoTagging, query: "same")
    try #require(mergedReversed.users.count == 1)
    #expect(mergedReversed.users[0].mediaTagging == false)
    #expect(first.mediaTagging == true)
  }
}
