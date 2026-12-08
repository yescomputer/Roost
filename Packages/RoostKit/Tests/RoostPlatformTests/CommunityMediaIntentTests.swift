import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct CommunityMediaIntentTests {
  private let owner = AccountRef(
    id: AccountID(userID: "synthetic-community-media-owner"), sessionGeneration: 1)
  private let target = CommunityDraftTarget(
    id: "synthetic-community", name: "Local group", broadcast: true)

  private func draft(count: Int) -> Draft {
    Draft(
      owner: owner.id, target: .community(target), text: "A colour note 🐦",
      attachments: (0..<count).map { index in
        let video = index == 1
        let alt = video ? nil : "Photo \(index) 🐦"
        return DraftAttachment(
          relativePath: "source-\(index)", contentType: video ? "video/mp4" : "image/png",
          byteCount: 1,
          upload: UploadedMedia(
            mediaID: "synthetic-media-\(index)", byteCount: 1,
            sha256: String(repeating: "a", count: 64), uploadedAt: Date(),
            altText: alt.map { .confirmed($0) }), altText: alt)
      })
  }

  @Test(arguments: [2, 3, 4])
  func communityEvidenceAndPolicyCannotInheritOrdinaryOrThreadCapabilities(count: Int) throws {
    let input = draft(count: count)
    let media = try #require(CommunityMediaIntent.evidence(input))
    #expect(media.count == count && media[1].kind == .video)
    #expect(MixedMediaIntent.evidence(input) == nil && ThreadMediaIntent.evidence(input) == nil)
    let ordinary = PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4)
    #expect(!ordinary.permits(input.attachments, target: input.target))
    let community = PostMediaPolicy(
      newPostMaximum: 0, replyMaximum: 0, quoteMaximum: 0, communityMaximum: 4)
    #expect(community.permits(input.attachments, target: input.target))
    #expect(!community.permits(input.attachments, target: .newPost))
    #expect(!community.permits(input.attachments, target: .reply(.init(postID: "parent"))))
    #expect(!community.permits([input.attachments[0]], target: input.target))
    #expect(!community.permits([input.attachments[1]], target: input.target))
    #expect(community.permits([], target: input.target))
  }

  @Test func intentRequiresAnIndependentCommunityAndConfirmedUploadedDescriptions() {
    var input = draft(count: 3)
    input.attachments[0].upload?.altText = .pending("Photo 0 🐦")
    #expect(CommunityMediaIntent.evidence(input) == nil)
    input = draft(count: 3)
    input.attachments[0].upload = nil
    #expect(CommunityMediaIntent.evidence(input) == nil)
    let independent = draft(count: 3)
    input = Draft(
      owner: independent.owner, target: independent.target, text: independent.text,
      attachments: independent.attachments, threadID: UUID())
    #expect(CommunityMediaIntent.evidence(input) == nil)
    input = draft(count: 3)
    input.poll = DraftPoll(choices: [], durationMinutes: 5)
    #expect(CommunityMediaIntent.evidence(input) == nil)
    input = draft(count: 3)
    input.target = .newPost
    #expect(CommunityMediaIntent.evidence(input) == nil)
  }

  @Test(arguments: [
    "none", "body", "author", "community", "order", "type", "alt", "quote", "unknown-quote",
    "parent", "conversation", "visibility",
  ])
  func independentFocalMustMatchWholeIntent(field: String) throws {
    let input = draft(count: 3)
    let media = try #require(CommunityMediaIntent.evidence(input))
    let post = PostIdentity(postID: "synthetic-created-community-post")
    var legacy: [String: JSONValue] = [
      "id_str": .string(post.postID), "user_id_str": .string(owner.id.userID),
      "conversation_id_str": .string(post.postID), "full_text": .string(input.text),
      "is_quote_status": .bool(false), "entities": .object(["urls": .array([])]),
    ]
    var evidence = media
    if field == "order" { evidence.reverse() }
    if field == "type" {
      evidence = evidence.map { .init(id: $0.id, kind: $0.kind == .video ? .photo : .video) }
    }
    if field == "alt" {
      evidence[0] = .init(id: evidence[0].id, kind: .photo, altText: "Different photograph")
    }
    legacy["extended_entities"] = .object([
      "media": .array(
        evidence.map { value in
          var m: [String: JSONValue] = [
            "id_str": .string(value.id), "type": .string(value.kind.rawValue),
          ]
          if let alt = value.altText { m["ext_alt_text"] = .string(alt) }
          return .object(m)
        })
    ])
    if field == "body" { legacy["full_text"] = .string("A changed note") }
    if field == "author" { legacy["user_id_str"] = .string("other-author") }
    if field == "quote" {
      legacy["is_quote_status"] = .bool(true)
      legacy["quoted_status_id_str"] = .string("quoted-post")
    }
    if field == "unknown-quote" { legacy["is_quote_status"] = nil }
    if field == "parent" {
      legacy["in_reply_to_status_id_str"] = .string("parent")
      legacy["in_reply_to_user_id_str"] = .string(owner.id.userID)
    }
    if field == "conversation" { legacy["conversation_id_str"] = .string("other-conversation") }
    let tweet: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string(post.postID), "legacy": .object(legacy),
      "core": .object([
        "user_results": .object(["result": .object(["rest_id": legacy["user_id_str"]!])])
      ]),
      "community_results": .object([
        "result": .object([
          "__typename": .string("Community"),
          "id_str": .string(field == "community" ? "other-community" : target.id),
        ])
      ]),
    ])
    let result: JSONValue =
      field == "visibility"
      ? .object(["__typename": .string("TweetWithVisibilityResults"), "tweet": tweet]) : tweet
    let data: JSONValue = .object([
      "timeline": .object([
        "instructions": .array([
          .object([
            "entries": .array([
              .object([
                "content": .object([
                  "itemContent": .object(["tweet_results": .object(["result": result])])
                ])
              ])
            ])
          ])
        ])
      ])
    ])
    let detail = try ThreadPostDetail.decode(data, timelinePath: ["timeline"], post: post)
    #expect(
      CommunityMediaIntent.matches(
        detail, post: post, text: input.text, target: target, media: media, owner: owner)
        == (field == "none"))
  }
}
