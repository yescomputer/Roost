import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostText
import Testing

@MainActor struct PostActionNormalizationTests {
  @Test(arguments: [JSONValue.bool(true), .bool(false), .null, .string("true"), .integer(1)])
  func sensitiveMuteAndPerMediaDownloadAreStrictTriStates(_ raw: JSONValue) async throws {
    var tweet = try #require(PostActionsTestTransport.tweet("SYNTHETIC-post").objectValue)
    var legacy = try #require(tweet["legacy"]?.objectValue)
    legacy["possibly_sensitive"] = raw
    legacy["conversation_muted"] = raw
    let media: JSONValue = .object([
      "id_str": .string("SYNTHETIC-media"), "type": .string("video"),
      "media_url_https": .string("https://example.invalid/a.jpg"),
      "allow_download_status": .object(["allow_download": raw]),
      "video_info": .object([
        "variants": .array([
          .object([
            "url": .string("https://example.invalid/a.mp4"), "content_type": .string("video/mp4"),
          ])
        ])
      ]),
    ])
    legacy["extended_entities"] = .object(["media": .array([media])])
    tweet["legacy"] = .object(legacy)
    let query = QueryIdentity(
      account: AccountID(userID: "100001"), timeline: .post, owner: "SYNTHETIC-post")
    let batch = try await TimelineNormalizer.normalize(
      PostActionsTestTransport.detail(.object(tweet), id: "SYNTHETIC-post"),
      profile: NormalizationProfile(
        name: "TweetDetail", version: 1,
        timelinePath: ["data", "threaded_conversation_with_injections_v2"], indexUnit: .utf16),
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: "SYNTHETIC"))
    let p = try #require(batch.entities.posts.first { $0.id.postID == "SYNTHETIC-post" })
    let expected = raw.boolValue
    #expect(p.possiblySensitive == expected.map(FieldInput.value) ?? .missing)
    #expect(
      batch.entities.postViewers.compactMap { $0.conversationMuted } == [
        expected.map(FieldInput.value) ?? .missing
      ])
    guard case .value(let parsed) = p.media else {
      Issue.record("No normalized media")
      return
    }
    #expect(parsed.first?.allowDownload == expected)
  }
  @Test func feedbackGraphRejectsBrokenLinksCyclesDuplicateKeysAndForeignOrigins() throws {
    let good = try PostActionsTestSystem.feedbackTree()
    #expect(good.roots == ["root"] && good.actions.count == 3)
    for (url, children) in [
      (
        "https://example.invalid/2/timeline/feedback.json?feedback_type=Novel&action_metadata=SYNTHETIC",
        [String]()
      ),
      ("/2/timeline/feedback.json?feedback_type=Novel&action_metadata=SYNTHETIC", ["missing"]),
      ("/2/timeline/feedback.json?feedback_type=Novel&action_metadata=SYNTHETIC", ["root"]),
      ("/2/timeline/feedback.json?feedback_type=Novel&action_metadata=SYNTHETIC&undo=true", []),
    ] {
      let row: JSONValue = .object([
        "key": .string("root"),
        "value": .object([
          "feedbackType": .string("Novel"),
          "prompt": .string("SYNTHETIC prompt"), "confirmation": .string("SYNTHETIC confirmation"),
          "feedbackUrl": .string(url),
          "hasUndoAction": .bool(true), "childKeys": .array(children.map(JSONValue.string)),
        ]),
      ])
      #expect(
        TimelineFeedback.decode(keys: .array([.string("root")]), actions: .array([row])) == nil)
      #expect(
        TimelineFeedback.decode(keys: .array([.string("root")]), actions: .array([row, row])) == nil
      )
    }
  }
  @Test func feedbackSurvivesLiveStoreProjectionButNeverEncodesOpaqueMetadata() async throws {
    let system = try await PostActionsTestSystem.make()
    defer { system.base.close() }
    let position = try await system.seedFeedback()
    let snapshot = try await system.store.snapshot(position.binding)
    #expect(
      snapshot.state.entries.first { $0.id.entryID == "target" }?.feedback?.actions.count == 3)
    let archive = TimelineArchive(snapshot: snapshot)
    let data = try JSONEncoder().encode(archive)
    #expect(!String(decoding: data, as: UTF8.self).contains("action_metadata"))
    let decoded = try JSONDecoder().decode(TimelineArchive.self, from: data)
    #expect(decoded.entries.allSatisfy { $0.feedback == nil })
  }
}

extension PostActionNormalizationTests {
  @Test(arguments: [false, true])
  func rootAndLegacyMuteAliasesUseTheSameRestrictionUnionInReadsAndReadback(_ legacyValue: Bool)
    async throws
  {
    let id = "SYNTHETIC-post"
    var tweet = try #require(PostActionsTestTransport.tweet(id, muted: legacyValue).objectValue)
    tweet["conversation_muted"] = .bool(!legacyValue)
    let response = PostActionsTestTransport.detail(.object(tweet), id: id)
    let path = ["data", "threaded_conversation_with_injections_v2"]
    let detail = try ThreadPostDetail.decode(response, timelinePath: path, post: .init(postID: id))
    #expect(detail.conversationMuted == true)
    let query = QueryIdentity(account: .init(userID: "100001"), timeline: .post, owner: id)
    let batch = try await TimelineNormalizer.normalize(
      response,
      profile: NormalizationProfile(
        name: "TweetDetail", version: 1, timelinePath: path, indexUnit: .utf16),
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: "SYNTHETIC"))
    #expect(
      batch.entities.postViewers.compactMap { $0.conversationMuted }.allSatisfy {
        $0 == .value(true)
      })
  }
}
