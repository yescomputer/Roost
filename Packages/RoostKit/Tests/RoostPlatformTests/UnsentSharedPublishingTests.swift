import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@testable import RoostPersistence

/// The public branches touched by the common draft barrier and CE-03 ACK helper. The real
/// publisher, protocol normalization, request lease and SQLite store execute in every case.
@MainActor @Suite(.serialized) struct UnsentSharedPublishingTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let file = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/CommunityPosts"))
    return try #require(JSONValue.parse(Data(contentsOf: file)).at(["payload"]))
  }
  private func detail(video: Bool) -> JSONValue {
    let media: JSONValue = .object([
      "id_str": .string("SYNTHETIC-source-media"), "type": .string("video"),
      "media_url_https": .string("https://pbs.twimg.com/SYNTHETIC.jpg"),
      "video_info": .object(["variants": .array([])]),
    ])
    let tweet: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("2100000000000000001"),
      "core": .object([
        "user_results": .object([
          "result": .object([
            "rest_id": .string("100002"), "privacy": .object(["protected": .bool(false)]),
          ])
        ])
      ]),
      "legacy": .object([
        "id_str": .string("2100000000000000001"), "user_id_str": .string("100002"),
        "conversation_id_str": .string("2100000000000000001"),
        "full_text": .string("SYNTHETIC source"), "is_quote_status": .bool(false),
        "entities": .object(["media": .array(video ? [media] : []), "urls": .array([])]),
        "extended_entities": .object(["media": .array(video ? [media] : [])]),
      ]),
    ])
    return .object([
      "data": .object([
        "threaded_conversation_with_injections_v2": .object([
          "instructions": .array([
            .object([
              "entries": .array([
                .object([
                  "content": .object([
                    "itemContent": .object(["tweet_results": .object(["result": tweet])])
                  ])
                ])
              ])
            ])
          ])
        ])
      ])
    ])
  }
  private func attachment(_ id: String, video: Bool = false) -> DraftAttachment {
    DraftAttachment(
      relativePath: id + (video ? ".mp4" : ".png"),
      contentType: video ? "video/mp4" : "image/png", byteCount: 8,
      upload: UploadedMedia(
        mediaID: id, byteCount: 8, sha256: String(repeating: "a", count: 64), uploadedAt: Date(),
        category: video ? "amplify_video" : "tweet_image"))
  }
  @Test(
    arguments: [
      "plain", "poll", "tags", "gif", "sourceVideo", "targetMixed", "community", "thread",
      "threadMixed",
    ],
    ["beforeWrite", "refusal", "unknown", "ackCommit"])
  func publicPublishingBranchesKeepTheirStageAndBarrier(_ route: String, _ stage: String)
    async throws
  {
    let s = try await UnsentTestSystem.make(
      stage == "refusal" ? .refusal : (stage == "unknown" ? .timeout : .none), disk: true)
    defer { s.close() }
    var draft = Draft(owner: s.owner.id, target: .newPost, text: "SYNTHETIC shared branch")
    if route == "poll" {
      draft.poll = DraftPoll(
        choices: [.init(label: "One"), .init(label: "Two")], durationMinutes: 60)
    } else if route == "tags" {
      draft.attachments = [attachment("SYNTHETIC-photo")]
      draft.attachments[0].taggedUsers = [
        try #require(
          MediaTaggedUser(
            user: UserIdentity(userID: "100002"), name: "SYNTHETIC", username: "synthetic"))
      ]
      await s.transport.setReadFixture(
        "typeahead.json",
        .object([
          "query": .string("synthetic"),
          "users": .array([
            .object([
              "id_str": .string("100002"), "name": .string("SYNTHETIC"),
              "screen_name": .string("synthetic"), "can_media_tag": .bool(true),
            ])
          ]),
        ]))
    } else if route == "gif" {
      let address = try #require(
        URL(string: "https://media3.giphy.com/media/v1.synthetic/SYNTHETIC/giphy.gif"))
      let gif = try #require(
        DraftRemoteGif(
          provider: .giphy, assetID: "SYNTHETIC-gif", sourceURL: address, previewURL: address,
          thumbnailURL: nil, originalAltText: "SYNTHETIC gif", width: 1, height: 1))
      var item = DraftAttachment(remoteGif: gif, altText: "SYNTHETIC gif")
      item.upload = UploadedMedia(
        mediaID: "SYNTHETIC-gif-media", byteCount: 0, sha256: gif.assetID, uploadedAt: Date(),
        altText: .confirmed("SYNTHETIC gif"), category: "tweet_gif",
        gifOrigin: UploadedGifOrigin(provider: .giphy, assetID: gif.assetID))
      draft.attachments = [item]
    } else if route == "sourceVideo" {
      draft.videoSource = DraftVideoSource(
        post: PostIdentity(postID: "2100000000000000001"), author: UserIdentity(userID: "100002"),
        username: "synthetic")
      await s.transport.setReadFixture("TweetDetail", detail(video: true))
    } else if route == "targetMixed" || route == "threadMixed" {
      draft.attachments = [
        attachment("SYNTHETIC-photo"), attachment("SYNTHETIC-video", video: true),
      ]
      if route == "targetMixed" {
        draft.target = .quote(PostIdentity(postID: "2100000000000000001"))
        await s.transport.setReadFixture("TweetDetail", detail(video: false))
      }
    } else if route == "community" {
      let header = try fixture("member-header")
      let id = try #require(
        header.at(["data", "communityResults", "result", "id_str"])?.stringValue)
      draft.target = .community(
        CommunityDraftTarget(id: id, name: "SYNTHETIC community", broadcast: true))
      await s.transport.setReadFixture("CommunitiesFetchOneQuery", header)
    }
    let threads = ThreadDraftStore(persistence: s.database)
    let grant: ThreadRunGrant?
    if route.hasPrefix("thread") {
      let group = try await threads.save(
        ThreadDraft(
          owner: s.owner.id,
          items: [
            draft, Draft(owner: s.owner.id, target: .newPost, text: "SYNTHETIC next"),
          ]), owner: s.owner)
      grant = try await threads.begin(group, owner: s.owner)
      draft = try #require(group.items.first)
    } else {
      grant = nil
      draft = try await s.drafts.save(draft, owner: s.owner)
    }
    let uploader = MediaUploader(
      commands: LiveMediaUploadCommands(context: s.context, catalog: ReviewedMediaUploadCatalog()),
      policy: try ProcessingWaitPolicy(), scratch: s.root)
    let publisher = PublishCoordinator(
      drafts: s.drafts, attachments: AttachmentStore(root: s.root), uploader: uploader,
      publisher: LivePostPublisher(context: s.context, catalog: ReviewedPublishingCatalog()),
      category: { file, _ in
        file.isRemote
          ? "tweet_gif" : (file.contentType == "video/mp4" ? "amplify_video" : "tweet_image")
      },
      metadata: LivePhotoMetadata(context: s.context, catalog: ReviewedPhotoMetadataCatalog()),
      animatedUploader: uploader, videoUploader: uploader,
      pollCards: LivePollCardCreator(context: s.context).cardCapabilities, threadDrafts: threads,
      sourceGifs: LiveSourceGifUploads(
        context: s.context, catalog: ReviewedSourceGIFUploadCatalog()),
      mediaPolicy: PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4),
      threadMediaPolicy: PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4))
    let commitAttempts = Mutex(0)
    if stage == "ackCommit" {
      await s.transport.setAfterWrite {
        await s.database.setPublicationCommitBoundary {
          let count = commitAttempts.withLock {
            $0 += 1
            return $0
          }
          if count == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        }
      }
    }
    do {
      _ = try await publisher.publish(
        draft, owner: s.owner, threadRun: grant,
        progress: { progress in
          if stage == "beforeWrite", progress.stage == .publishing {
            throw CocoaError(.fileReadNoPermission)
          }
        })
      Issue.record("The injected stage must reach the public caller: \(route)/\(stage)")
    } catch let failure as PublishFailure {
      #expect(failure.dispatched == (stage != "beforeWrite"))
      if stage == "refusal" { #expect(failure.refusalCodes == [186]) }
    }
    let creates = await s.transport.requests.filter { $0.url?.lastPathComponent == "CreateTweet" }
      .count
    #expect(creates == (stage == "beforeWrite" ? 0 : 1))
    let receipt = try await s.drafts.publication(for: draft.id, owner: s.owner)
    if stage == "beforeWrite" || stage == "refusal" {
      #expect(receipt == nil)
    } else {
      #expect(receipt != nil && receipt?.post == nil)
      if stage == "ackCommit" { #expect(commitAttempts.withLock { $0 } == 1) }
      do { _ = try await publisher.publish(draft, owner: s.owner, threadRun: grant) } catch {}
      #expect(
        await s.transport.requests.filter { $0.url?.lastPathComponent == "CreateTweet" }.count == 1)
    }
    if let grant { await threads.end(grant) }
  }
}
