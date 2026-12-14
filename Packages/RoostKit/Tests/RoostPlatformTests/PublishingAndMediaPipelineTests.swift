import CryptoKit
import Foundation
import ImageIO
import RoostContracts
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostApplication
@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform
@testable import RoostSynthetic

@MainActor struct PublishTests {
  @Test(.timeLimit(.minutes(1)))
  func test_ACTION_06_processingMediaBlocksCreateAndFailuresKeepCompletedStages() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let attachments = AttachmentStore(root: root)
    var imported: [DraftAttachment] = []
    for size in [1000, 2000] {
      let picked = root.appendingPathComponent("\(size).jpg")
      try SyntheticPhotoFixture.write(to: picked, type: .jpeg, width: size)
      imported.append(
        try attachments.importFile(from: picked, owner: owner.id, contentType: "image/jpeg"))
    }
    let drafts = DraftStore(persistence: f.store)
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "with photos", attachments: imported),
      owner: owner)
    let media = ScriptedMedia(stuckCalls: [2])
    let publisher = ScriptedPublisher()
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: media, policy: try ProcessingWaitPolicy(deadline: .seconds(120)),
        scratch: root.appendingPathComponent("scratch"), clock: InstantClock()),
      publisher: publisher, category: { _, _ in "synthetic_image" })

    // The second photo never finishes processing: nothing is created, the first stays uploaded.
    var failure: PublishFailure?
    do { _ = try await coordinator.publish(saved, owner: owner) } catch let error as PublishFailure
    {
      failure = error
    }
    #expect(failure?.stage == .uploading)
    #expect(await publisher.created.isEmpty)
    let kept = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(kept.attachments.map(\.upload?.mediaID) == ["media-1", nil])
    #expect(failure?.draft == kept)

    // Retrying uploads only what is missing; a failed create keeps the draft and its uploads.
    await media.unstick()
    await publisher.failing()
    do { _ = try await coordinator.publish(kept, owner: owner) } catch let error as PublishFailure {
      failure = error
    }
    #expect(failure?.stage == .publishing)
    #expect(await media.initialized == 3)
    let retried = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(retried.attachments.map(\.upload?.mediaID) == ["media-1", "media-3"])
    // The failed create may still have posted: no resend until it is explicitly acknowledged.
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(retried, owner: owner)
    }
    let receipt = try #require(try await drafts.publication(for: retried.id, owner: owner))
    let acknowledged = try #require(
      try await coordinator.acknowledgeUncertainPost(
        retried.id, owner: owner, attempt: receipt.attempt))
    #expect(acknowledged.attachments.map(\.upload?.mediaID) == ["media-1", "media-3"])
    let post = try await coordinator.publish(acknowledged, owner: owner)
    #expect(post == PostIdentity(postID: "published-2"))
    #expect(await publisher.created == [["media-1", "media-3"], ["media-1", "media-3"]])
    #expect(await media.initialized == 3)
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
  }
}

/// The Debug-only synthetic source that UI tests use instead of X.
@MainActor struct PostPublishingTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws
      -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }

  private func pipeline(_ transport: ScriptedTransport) throws -> RequestPipeline {
    let clock = MonotonicRequestClock()
    return RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: OpenGate(),
      random: { 0.5 })
  }

  private static func fixture(_ name: String, in folder: String = "Publishing") throws -> Data {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/" + folder))
    let object = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    return try JSONSerialization.data(withJSONObject: try #require(object["payload"]))
  }

  private func publisher(_ service: AccountService, _ transport: ScriptedTransport) throws
    -> LivePostPublisher
  {
    LivePostPublisher(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedPublishingCatalog(),
      quoteAddress: { post, _ in URL(string: "https://x.com/someone/status/" + post.postID) }
    )
  }

  private func body(_ request: URLRequest?) throws -> [String: Any] {
    let data = try #require(request?.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  /// Every recorded answer names the new post; the request is the reviewed body with the text,
  /// plus `reply` for a reply and `attachment_url` for a quote, and the reviewed features.
  @Test func recordedCreatesNameTheNewPost() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql317Web12))
    let url = try #require(record.baseURL)
    let names = [
      "create-post-roost", "create-reply-roost", "create-quote-roost", "create-post-web",
    ]
    let transport = ScriptedTransport(
      try names.map { NetworkResponse(url: url, status: 200, body: try Self.fixture($0)) })
    let publisher = try publisher(f.service, transport)
    let target = PostIdentity(postID: "1790000000000000001")
    for (index, draftTarget) in [DraftTarget.newPost, .reply(target), .quote(target), .newPost]
      .enumerated()
    {
      let created = try await publisher.create(
        text: "A synthetic post.", target: draftTarget, mediaIDs: [], owner: owner)
      #expect(created.postID.hasPrefix("synthetic-"), "\(names[index])")
    }
    let sent = await transport.sent
    #expect(sent.count == 4)
    for request in sent {
      #expect(request.httpMethod == "POST" && request.url == url)
      #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-m1-POST")
      let object = try body(request)
      #expect(Set(object.keys) == ["features", "queryId", "variables"])
      #expect((object["features"] as? [String: Any])?.count == record.features?.count)
    }
    let variables = try sent.map { try #require(try body($0)["variables"] as? [String: Any]) }
    #expect(variables[0]["tweet_text"] as? String == "A synthetic post.")
    #expect(variables[0]["reply"] == nil && variables[0]["attachment_url"] == nil)
    // No photos: the observed empty media object.
    let media = try #require(variables[0]["media"] as? [String: Any])
    #expect((media["media_entities"] as? [Any])?.isEmpty == true)
    #expect(media["possibly_sensitive"] as? Bool == false)
    #expect(
      (variables[0]["semantic_annotation_options"] as? [String: String])
        == ["source": "UniversalLink"])
    let reply = try #require(variables[1]["reply"] as? [String: Any])
    #expect(reply["in_reply_to_tweet_id"] as? String == "1790000000000000001")
    #expect((reply["exclude_reply_user_ids"] as? [Any])?.isEmpty == true)
    #expect(
      variables[2]["attachment_url"] as? String
        == "https://x.com/someone/status/1790000000000000001")
    // More than four photos or an empty media ID: nothing more is sent.
    await #expect(throws: PublishingError.unavailable) {
      try await publisher.create(
        text: "With media.", target: .newPost, mediaIDs: ["1", "2", "3", "4", "5"], owner: owner)
    }
    await #expect(throws: PublishingError.unavailable) {
      try await publisher.create(
        text: "With media.", target: .newPost, mediaIDs: [""], owner: owner)
    }
    #expect(await transport.sent.count == 4)
  }

  /// A photo post names its uploaded media, without tags or a sensitive flag, and is confirmed
  /// like any post, including the recorded answers to photos that carry a description.
  @Test(arguments: [
    ("Publishing", "create-photo-web"), ("Publishing", "create-photo-roost"),
    ("PhotoAlt", "create-web"), ("PhotoAlt", "create-roost"),
  ])
  func photoPostsCarryTheirMediaIDs(_ folder: String, _ name: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-317" }?.baseURL)
    let answer = try Self.fixture(name, in: folder)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: answer)])
    let created = try await publisher(f.service, transport).create(
      text: "A photo.", target: .newPost, mediaIDs: ["m1", "m2"], owner: owner)
    let recorded = try JSONDecoder().decode(JSONValue.self, from: answer)
    #expect(
      created.postID
        == recorded.at(["data", "create_tweet", "tweet_results", "result", "rest_id"])?.stringValue)
    let variables = try #require(
      try body(await transport.sent.first)["variables"] as? [String: Any])
    let media = try #require(variables["media"] as? [String: Any])
    let entities = try #require(media["media_entities"] as? [[String: Any]])
    #expect(entities.map { $0["media_id"] as? String } == ["m1", "m2"])
    #expect(entities.allSatisfy { ($0["tagged_users"] as? [Any])?.isEmpty == true })
    #expect(media["possibly_sensitive"] as? Bool == false)
  }

  /// Deletion is confirmed only by `delete_tweet`; a business error is a failure.
  @Test func deletionsAreConfirmedOnlyByDeleteTweet() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-324" }?.baseURL)
    let transport = ScriptedTransport(
      try ["delete-roost", "delete-web", "delete-error"].map {
        NetworkResponse(url: url, status: 200, body: try Self.fixture($0))
      })
    let publisher = try publisher(f.service, transport)
    let post = PostIdentity(postID: "1790000000000000001")
    try await publisher.delete(post, owner: owner)
    try await publisher.delete(post, owner: owner)
    await #expect(throws: (any Error).self) { try await publisher.delete(post, owner: owner) }
    let sent = try #require(await transport.sent.first)
    let object = try body(sent)
    #expect(Set(object.keys) == ["queryId", "variables"])
    #expect(object["variables"] as? [String: String] == ["tweet_id": "1790000000000000001"])
  }

  @Test func publishingWithoutItsPrerequisitesIsNotSent() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let untouched = ScriptedTransport([])
    let unusable = LivePostPublisher(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: nil
    )
    await #expect(throws: PublishingError.unavailable) {
      try await unusable.create(text: "Text.", target: .newPost, mediaIDs: [], owner: owner)
    }
    await #expect(throws: PublishingError.unavailable) {
      try await unusable.delete(PostIdentity(postID: "1"), owner: owner)
    }
    #expect(await untouched.sent.isEmpty)
  }
}

/// Follows and unfollows through the account's request context: the reviewed form requests, the
/// recorded answers (the user as it stood before the change), and what is never sent.
@MainActor struct MediaUploadTests {
  @Test func processingPercentIsPreservedWithoutImplyingSuccess() throws {
    for percent in [0, 50, 100] {
      let value = JSONValue.object([
        "processing_info": .object([
          "state": .string("in_progress"), "progress_percent": .integer(Int64(percent)),
          "check_after_secs": .integer(1),
        ])
      ])
      #expect(
        try LiveMediaUploadCommands.processing(value, required: true)
          == .inProgress(checkAfterSeconds: 1, progressPercent: percent))
    }
    let pending = ProcessingState.pending(checkAfterSeconds: 1)
    #expect(
      try JSONDecoder().decode(ProcessingState.self, from: JSONEncoder().encode(pending)) == pending
    )
  }

  @Test func uploadAndDescriptionStagesSendASingleTransportAttempt() throws {
    let browser = try BrowserProfile(userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime)
    let upload = try #require(ReviewedMediaUploadCatalog().upload(browser: browser))
    let video = try #require(ReviewedVideoUploadCatalog().upload(browser: browser))
    let status = try #require(ReviewedVideoUploadCatalog().status(browser: browser))
    let metadata = try #require(ReviewedPhotoMetadataCatalog().profile(browser: browser))
    for endpoint in [upload.endpoint, video.endpoint, status.endpoint, metadata.endpoint] {
      #expect(endpoint.retry.maximumAttempts == 1 && endpoint.redirects.maximumHops == 0)
    }
  }
  @Test func ordinaryVideoProfileIsAvailableThroughTheProductionGate() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let address = try #require(EndpointRegistry.bundled.reviewed(.xMedia01Web6)?.baseURL)
    let initial = try Self.fixture("video-init-ordinary-roost")
    let transport = ScriptedTransport([NetworkResponse(url: address, status: 202, body: initial.0)])
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock)
    let commands = LiveMediaUploadCommands(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: Material()),
      catalog: ReviewedVideoUploadCatalog()
    )
    _ = try await commands.initialize(
      source: MediaUploadSource(
        totalBytes: 31_736_231, mediaType: "video/mp4", category: "amplify_video",
        segmentBytes: 8 * 1024 * 1024, originalMD5: String(repeating: "0", count: 32),
        durationMilliseconds: 21_067), owner: owner)
    #expect(await transport.sent.count == 1)
  }

  @Test func ordinaryVideoMaximumUsesTheFinalPartialSegmentWithoutOverflow() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let address = try #require(EndpointRegistry.bundled.reviewed(.xMedia01Web6)?.baseURL)
    let initial = try Self.fixture("video-init-ordinary-web")
    let transport = ScriptedTransport([
      NetworkResponse(url: address, status: 202, body: initial.0),
      NetworkResponse(url: address, status: 204, body: Data()),
    ])
    let commands = try commands(f.service, transport, catalog: ReviewedVideoUploadCatalog())
    let source = MediaUploadSource(
      totalBytes: 512_000_000, mediaType: "video/mp4", category: "amplify_video",
      segmentBytes: 8 * 1024 * 1024, originalMD5: String(repeating: "0", count: 32),
      durationMilliseconds: 140_000)
    let id = try await commands.initialize(source: source, owner: owner)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let bytes = Data(repeating: 7, count: 294_912)
    try bytes.write(to: file)
    try await commands.append(
      mediaID: id, segmentIndex: 61, segment: file, source: source, owner: owner)
    let digest = Insecure.MD5.hash(data: bytes).lowercaseHex
    let sent = await transport.sent
    #expect(Self.query(sent[0]).contains("total_bytes=512000000"))
    #expect(Self.query(sent[0]).contains("video_duration_ms=140000"))
    #expect(
      Self.query(sent[1]) == [
        "command=APPENDMULTI", "max_segment_size=294912",
        "media_id=" + id, "media_md5=" + digest, "segment_indexes=61",
      ])
    await #expect(throws: (any Error).self) {
      try await commands.append(
        mediaID: id, segmentIndex: 62, segment: file, source: source, owner: owner)
    }
    #expect(await transport.sent.count == 2)
  }

  @Test func threeVideoSegmentsUseTheirOwnLengthDigestAndIndex() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let address = try #require(EndpointRegistry.bundled.reviewed(.xMedia01Web5)?.baseURL)
    let initial = try Self.fixture("video-init-multipart-web")
    let finalized = try Self.fixture("video-finalize-multipart-web")
    let status = try Self.fixture("video-status-multipart-web")
    let transport = ScriptedTransport([
      NetworkResponse(url: address, status: 202, body: initial.0),
      NetworkResponse(url: address, status: 204, body: Data()),
      NetworkResponse(url: address, status: 204, body: Data()),
      NetworkResponse(url: address, status: 204, body: Data()),
      NetworkResponse(url: address, status: 200, body: finalized.0),
      NetworkResponse(url: address, status: 200, body: status.0),
    ])
    let commands = try commands(f.service, transport, catalog: ReviewedVideoUploadCatalog())
    let chunk = VideoUploadPreparation.publishingSegmentBytes
    let source = MediaUploadSource(
      totalBytes: 2 * chunk + 17, mediaType: "video/mp4", category: "amplify_video",
      segmentBytes: chunk, originalMD5: String(repeating: "0", count: 32),
      durationMilliseconds: 18000)
    let id = try await commands.initialize(source: source, owner: owner)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    for index in 0..<3 {
      let bytes = Data(repeating: UInt8(index + 1), count: index < 2 ? chunk : 17)
      try bytes.write(to: file)
      try await commands.append(
        mediaID: id, segmentIndex: index, segment: file, source: source, owner: owner)
      let digest = Insecure.MD5.hash(data: bytes).lowercaseHex
      let sent = await transport.sent
      #expect(
        Self.query(sent[index + 1]) == [
          "command=APPENDMULTI", "max_segment_size=\(bytes.count)", "media_id=" + id,
          "media_md5=" + digest, "segment_indexes=\(index)",
        ])
      #expect(digest != source.originalMD5)
      #expect(sent[index + 1].httpBody?.count ?? 0 > bytes.count)
    }
    #expect(
      try await commands.finalize(mediaID: id, originalMD5: source.originalMD5, owner: owner)
        == .pending(checkAfterSeconds: 1))
    #expect(try await commands.status(mediaID: id, owner: owner) == .succeeded)
    #expect(await transport.sent.count == 6)
  }

  @Test(arguments: [-1, 3, 2])
  func videoRejectsOutOfRangeAndTruncatedSegments(index: Int) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    let commands = try commands(f.service, transport, catalog: ReviewedVideoUploadCatalog())
    let chunk = VideoUploadPreparation.publishingSegmentBytes
    let source = MediaUploadSource(
      totalBytes: 2 * chunk + 17, mediaType: "video/mp4", category: "amplify_video",
      segmentBytes: chunk, originalMD5: String(repeating: "0", count: 32),
      durationMilliseconds: 18000)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(repeating: 1, count: 16).write(to: file)
    await #expect(throws: (any Error).self) {
      try await commands.append(
        mediaID: "synthetic", segmentIndex: index, segment: file, source: source, owner: owner)
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test(arguments: [
    ("video-init-small-web", "video-finalize-small-web", "video-status-small-web"),
    ("video-init-large-web", "video-finalize-large-web", "video-status-large-web"),
    ("video-init-roost", "video-finalize-roost", "video-status-roost"),
    ("video-init-multipart-web", "video-finalize-multipart-web", "video-status-multipart-web"),
    (
      "video-init-multipart-roost", "video-finalize-multipart-roost", "video-status-multipart-roost"
    ),
    ("video-init-ordinary-web", "video-finalize-ordinary-web", "video-status-ordinary-web"),
    ("video-init-ordinary-roost", "video-finalize-ordinary-roost", "video-status-ordinary-roost"),
  ])
  func videoUsesMeasuredDurationWholeFileMD5AndOneAppendMulti(
    _ initialName: String, _ finalName: String, _ statusName: String
  ) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let address = try #require(EndpointRegistry.bundled.reviewed(.xMedia01Web4)?.baseURL)
    let initial = try Self.fixture(initialName)
    let finalized = try Self.fixture(finalName)
    let status = try Self.fixture(statusName)
    #expect(initial.1 == finalized.1 && initial.1 == status.1)
    let transport = ScriptedTransport([
      NetworkResponse(url: address, status: 202, body: initial.0),
      NetworkResponse(url: address, status: 204, body: Data()),
      NetworkResponse(url: address, status: 200, body: finalized.0),
      NetworkResponse(url: address, status: 200, body: status.0),
    ])
    let commands = try commands(f.service, transport, catalog: ReviewedVideoUploadCatalog())
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data([1, 2, 3]).write(to: file)
    let source = MediaUploadSource(
      totalBytes: 3, mediaType: "video/mp4", category: "amplify_video",
      segmentBytes: 3, originalMD5: "5289df737df57326fcdd22597afb1fac", durationMilliseconds: 3000)
    let id = try await commands.initialize(source: source, owner: owner)
    try await commands.append(
      mediaID: id, segmentIndex: 0, segment: file, source: source, owner: owner)
    #expect(
      try await commands.finalize(mediaID: id, originalMD5: source.originalMD5, owner: owner)
        == .pending(checkAfterSeconds: 1))
    #expect(try await commands.status(mediaID: id, owner: owner) == .succeeded)
    let requests = await transport.sent
    #expect(requests.map(\.httpMethod) == ["POST", "POST", "POST", "GET"])
    #expect(Self.query(requests[0]).contains("video_duration_ms=3000"))
    #expect(
      Self.query(requests[1]) == [
        "command=APPENDMULTI", "max_segment_size=3", "media_id=" + id,
        "media_md5=" + source.originalMD5, "segment_indexes=0",
      ])
    #expect(Self.query(requests[2]) == ["command=FINALIZE", "allow_async=true", "media_id=" + id])
    #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "x-client-transaction-id") == nil })
  }

  @Test(arguments: [0, 1, 2, 3, 4, 5, 6, 7])
  func videoRejectsMissingFactsOversizeAndUnreviewedSegments(mode: Int) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    let commands = try commands(f.service, transport, catalog: ReviewedVideoUploadCatalog())
    let source = MediaUploadSource(
      totalBytes: mode == 1 ? 512_000_001 : 3, mediaType: "video/mp4",
      category: mode == 2 ? "tweet_video" : "amplify_video",
      segmentBytes: mode == 1 ? 8 * 1024 * 1024 : mode == 3 ? 2 : 3,
      originalMD5: mode == 4 ? "bad" : "5289df737df57326fcdd22597afb1fac",
      durationMilliseconds: mode == 0 ? nil : mode == 6 ? 0 : mode == 7 ? 140_001 : 3000)
    if mode == 5 {
      let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: file) }
      try Data([1, 2, 3]).write(to: file)
      await #expect(throws: (any Error).self) {
        try await commands.append(
          mediaID: "synthetic", segmentIndex: 1, segment: file,
          source: source, owner: owner)
      }
    } else {
      await #expect(throws: (any Error).self) {
        try await commands.initialize(source: source, owner: owner)
      }
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test(arguments: [
    ("gif-init-web", "gif-finalize-web", "gif-status-web"),
    ("gif-init-roost", "gif-finalize-roost", "gif-status-roost"),
  ])
  func gifUploadUsesReviewedStepsAndWaitsForExplicitSuccess(
    _ initialName: String, _ finalName: String, _ statusName: String
  ) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let address = try #require(EndpointRegistry.bundled.reviewed(.xMedia01Web2)?.baseURL)
    let initial = try Self.fixture(initialName)
    let finalized = try Self.fixture(finalName)
    let status = try Self.fixture(statusName)
    #expect(initial.1 == finalized.1 && initial.1 == status.1)
    let transport = ScriptedTransport([
      NetworkResponse(url: address, status: 202, body: initial.0),
      NetworkResponse(url: address, status: 204, body: Data()),
      NetworkResponse(url: address, status: 200, body: finalized.0),
      NetworkResponse(url: address, status: 200, body: status.0),
    ])
    let commands = try commands(f.service, transport, catalog: ReviewedGIFUploadCatalog())
    let id = try await commands.initialize(
      totalBytes: 3, mediaType: "image/gif", category: "tweet_gif", owner: owner)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data([1, 2, 3]).write(to: file)
    let transferred = Mutex<[Int]>([])
    try await commands.append(
      mediaID: id, segmentIndex: 0, segment: file, owner: owner,
      progress: { value in transferred.withLock { $0.append(value) } })
    #expect(transferred.withLock { $0 } == [3])
    #expect(
      try await commands.finalize(mediaID: id, originalMD5: "unused", owner: owner)
        == .pending(checkAfterSeconds: 1))
    #expect(try await commands.status(mediaID: id, owner: owner) == .succeeded)
    let requests = await transport.sent
    #expect(requests.count == 4)
    #expect(requests.map(\.httpMethod) == ["POST", "POST", "POST", "GET"])
    let queries = requests.map {
      Dictionary(
        uniqueKeysWithValues: URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)!
          .queryItems!.map { ($0.name, $0.value!) })
    }
    #expect(queries[0]["media_category"] == "tweet_gif")
    #expect(Set(queries[2].keys) == ["command", "media_id"])
    #expect(queries[3]["command"] == "STATUS")
    #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "x-client-transaction-id") == nil })
  }

  @Test(arguments: [
    "{}", "{\"processing_info\":null}", "{\"processing_info\":[]}",
    "{\"processing_info\":{\"state\":\"unknown\"}}",
    "{\"processing_info\":{\"state\":\"pending\",\"check_after_secs\":-1}}",
    "{\"processing_info\":{\"state\":\"pending\",\"check_after_secs\":1.5}}",
    "{\"processing_info\":{\"state\":\"succeeded\",\"progress_percent\":101}}",
    "{\"processing_info\":{\"state\":\"succeeded\",\"error\":{}}}",
  ])
  func gifProcessingNeverInfersSuccessFromMalformedAnswers(json: String) throws {
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    #expect(throws: PublishingError.rejected) {
      try LiveMediaUploadCommands.processing(value, required: true)
    }
  }

  @Test(arguments: ["web-empty", "roost-empty", "metadata-error"])
  func photoMetadataFixturesConfirmOrRefuseAsRecorded(name: String) async throws {
    let file = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/PhotoAlt")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    let payload = try #require(fixture.at(["payload"]))
    let status = Int(try #require(payload.at(["httpStatus"])?.integerValue))
    let body: Data
    if let value = payload.at(["json"]) {
      body = try JSONEncoder().encode(value)
    } else {
      #expect(payload.at(["bodyBytes"]) == .integer(0))
      body = Data()
    }
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.xMedia02Web1)?.baseURL)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: status, body: body)])
    if name == "metadata-error" {
      await #expect(throws: (any Error).self) {
        try await metadata(f.service, transport).setAltText(
          "A bridge.", mediaID: "opaque", owner: owner)
      }
    } else {
      try await metadata(f.service, transport).setAltText(
        "A bridge.", mediaID: "opaque", owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }

  private static func photoAltPayload(_ name: String) throws -> JSONValue {
    let file = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/PhotoAlt")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    #expect(fixture.at(["contractID"]) == .string("X-MEDIA-02"))
    return try #require(fixture.at(["payload"]))
  }

  /// Each recorded metadata body is exactly what `setMetadata` sends for its description and
  /// warnings: the warnings in X's order whatever order they were chosen in, no warning field
  /// when none is chosen, and the observed download companion.
  @Test(arguments: [
    "warning-request-metadata", "warning-request-metadata-alt", "warning-request-clear",
  ])
  func photoWarningRequestsSendTheRecordedBody(name: String) async throws {
    let variables = try #require(try Self.photoAltPayload(name).at(["request", "variables"]))
    let mediaID = try #require(variables.at(["media_id"])?.stringValue)
    let recorded = variables.at(["sensitive_media_warning"])?.arrayValue ?? []
    let warning = recorded.compactMap {
      $0.stringValue.flatMap(MediaSensitiveWarning.init(rawValue:))
    }
    #expect(warning.count == recorded.count)
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.xMedia02Web2)?.baseURL)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: Data())])
    try await metadata(f.service, transport).setMetadata(
      altText: variables.at(["alt_text", "text"])?.stringValue, warning: warning.reversed(),
      mediaID: mediaID, owner: owner)
    let sent = await transport.sent
    #expect(sent.count == 1)
    let request = try #require(sent.first)
    #expect(request.url == url && request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    #expect(body == variables)
  }

  /// A warning is confirmed only by the recorded empty 200; an error or any body refuses it,
  /// and nothing is sent again.
  @Test(arguments: ["warning-empty-web", "warning-error-synthetic", "warning-nonempty-synthetic"])
  func photoWarningAnswersConfirmOnlyTheRecordedEmpty200(name: String) async throws {
    let payload = try Self.photoAltPayload(name)
    let status = Int(try #require(payload.at(["httpStatus"])?.integerValue))
    let json = payload.at(["json"])
    #expect((json == nil) == (payload.at(["bodyBytes"]) == .integer(0)))
    let body = try json.map { try JSONEncoder().encode($0) } ?? Data()
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.xMedia02Web2)?.baseURL)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: status, body: body)])
    let source = try metadata(f.service, transport)
    if json == nil {
      try await source.setMetadata(
        altText: nil, warning: [.other], mediaID: "opaque", owner: owner)
    } else {
      await #expect(throws: (any Error).self) {
        try await source.setMetadata(
          altText: nil, warning: [.other], mediaID: "opaque", owner: owner)
      }
    }
    let sent = await transport.sent
    #expect(sent.count == 1)
    let sentBody = try JSONDecoder().decode(
      JSONValue.self, from: #require(sent.first?.httpBody))
    #expect(sentBody.at(["sensitive_media_warning"]) == .array([.string("other")]))
    #expect(sentBody.at(["alt_text"]) == nil)
  }

  private func metadata(
    _ service: AccountService, _ transport: ScriptedTransport,
    catalog: ReviewedPhotoMetadataCatalog? = ReviewedPhotoMetadataCatalog()
  ) throws -> LivePhotoMetadata {
    LivePhotoMetadata(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: catalog
    )
  }

  @Test func photoDescriptionUsesTheObservedJSONAndConfirmsOnlyAnEmpty200() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.xMedia02Web1)?.baseURL)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: Data())])
    try await metadata(f.service, transport).setAltText(
      "A bridge. 桥 🐦", mediaID: "90071992547409931234", owner: owner)
    let request = try #require(await transport.sent.first)
    #expect(request.url == url && request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-m1-POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    #expect(
      body
        == .object([
          "media_id": .string("90071992547409931234"),
          "alt_text": .object(["text": .string("A bridge. 桥 🐦")]),
          "allow_download_status": .object(["allow_download": .string("true")]),
        ]))
  }

  @Test(arguments: [
    (200, "{}"), (200, "<html>login</html>"), (200, "{\"errors\":[{\"code\":89}]}"), (204, ""),
    (201, ""), (403, ""), (429, "{\"errors\":[{\"code\":88}]}"), (500, ""),
  ])
  func photoDescriptionRefusalsAreNeverConfirmedOrRetried(status: Int, body: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.xMedia02Web1)?.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: status, body: Data(body.utf8))
    ])
    await #expect(throws: (any Error).self) {
      try await metadata(f.service, transport).setAltText(
        "A bridge.", mediaID: "opaque", owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }

  @Test func invalidOrUnavailablePhotoDescriptionsSendNothing() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    for text in ["", " \n", String(repeating: "🐦", count: 501)] {
      await #expect(throws: PublishingError.unavailable) {
        try await metadata(f.service, transport).setAltText(text, mediaID: "opaque", owner: owner)
      }
    }
    await #expect(throws: PublishingError.unavailable) {
      try await metadata(f.service, transport, catalog: nil)
        .setAltText("A bridge.", mediaID: "opaque", owner: owner)
    }
    // Signing in to the account again replaces the session the description was written for.
    try await f.signIn("100001")
    await #expect(throws: (any Error).self) {
      try await metadata(f.service, transport).setAltText(
        "A bridge.", mediaID: "opaque", owner: owner)
    }
    #expect(await transport.sent.isEmpty)
  }

  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws
      -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }

  private func pipeline(_ transport: ScriptedTransport) throws -> RequestPipeline {
    let clock = MonotonicRequestClock()
    return RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: OpenGate(),
      random: { 0.5 })
  }

  private func commands(
    _ service: AccountService, _ transport: ScriptedTransport,
    catalog: (any MediaUploadRequestCatalog)? = ReviewedMediaUploadCatalog()
  ) throws -> LiveMediaUploadCommands {
    LiveMediaUploadCommands(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material()),
      catalog: catalog
    )
  }

  /// The fixture's answer and the media ID it names.
  private static func fixture(_ name: String) throws -> (Data, String) {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/MediaUpload"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let payload = try #require(fixture.at(["payload"]))
    let id = try #require(payload.at(["media_id_string"])?.stringValue)
    return (try JSONEncoder().encode(payload), id)
  }

  private static func query(_ request: URLRequest) -> [String] {
    (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map {
      $0.name + "=" + ($0.value ?? "")
    }
  }

  @Test(arguments: [("init-web", "finalize-web"), ("init-roost-1", "finalize-roost-1")])
  func eachStepIsSentAsReviewedAndConfirmedByItsAnswer(_ initName: String, _ finalName: String)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.xMedia01Web1)?.baseURL)
    #expect(url.absoluteString == "https://upload.x.com/i/media/upload.json")
    let (initAnswer, initID) = try Self.fixture(initName)
    let (finalAnswer, finalID) = try Self.fixture(finalName)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 202, body: initAnswer),
      NetworkResponse(url: url, status: 204, body: Data()),
      NetworkResponse(url: url, status: 201, body: finalAnswer),
    ])
    let commands = try commands(f.service, transport)
    #expect(
      try await commands.initialize(
        totalBytes: 50449, mediaType: "image/png", category: "tweet_image", owner: owner)
        == initID)
    let segment = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".part")
    defer { try? FileManager.default.removeItem(at: segment) }
    try Data("SYNTHETIC-SEGMENT".utf8).write(to: segment)
    try await commands.append(mediaID: finalID, segmentIndex: 0, segment: segment, owner: owner)
    #expect(
      try await commands.finalize(mediaID: finalID, originalMD5: "0f1e", owner: owner)
        == .succeeded)
    let sent = await transport.sent
    try #require(sent.count == 3)
    #expect(
      Self.query(sent[0]) == [
        "command=INIT", "media_category=tweet_image", "media_type=image/png", "total_bytes=50449",
      ])
    #expect(Self.query(sent[1]) == ["command=APPEND", "media_id=" + finalID, "segment_index=0"])
    #expect(
      Self.query(sent[2]) == ["command=FINALIZE", "media_id=" + finalID, "original_md5=0f1e"])
    for request in sent {
      #expect(request.httpMethod == "POST")
      #expect(
        request.url?.host() == "upload.x.com" && request.url?.path() == "/i/media/upload.json")
      #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == nil)
      #expect(request.value(forHTTPHeaderField: "x-twitter-auth-type") == "OAuth2Session")
      // A browser adds these to its cross-origin request; without them X refused INIT (403).
      #expect(request.value(forHTTPHeaderField: "origin") == "https://x.com")
      #expect(request.value(forHTTPHeaderField: "referer") == "https://x.com/")
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    }
    #expect(sent[0].httpBody == nil && sent[2].httpBody == nil)
    let type = try #require(sent[1].value(forHTTPHeaderField: "Content-Type"))
    #expect(type.hasPrefix("multipart/form-data; boundary="))
    let multipart = String(decoding: try #require(sent[1].httpBody), as: UTF8.self)
    #expect(multipart.contains("name=\"media\"; filename=\"blob\""))
    #expect(multipart.contains("SYNTHETIC-SEGMENT"))
    let files = await transport.uploadedFiles
    #expect(files.count == 1)
    #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
  }

  /// FINALIZE for another media does not confirm; a reported processing state is kept; STATUS
  /// and anything outside the review are never sent.
  @Test func onlyReviewedStepsAndMatchingAnswersCount() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.xMedia01Web1)?.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(
        url: url, status: 201, body: Data(#"{"media_id_string":"other"}"#.utf8)),
      NetworkResponse(
        url: url, status: 201,
        body: Data(
          #"{"media_id_string":"m1","processing_info":{"state":"pending","check_after_secs":5}}"#
            .utf8)),
      NetworkResponse(url: url, status: 202, body: Data(#"{"expires_after_secs":1}"#.utf8)),
    ])
    let commands = try commands(f.service, transport)
    await #expect(throws: (any Error).self) {
      try await commands.finalize(mediaID: "m1", originalMD5: "0f1e", owner: owner)
    }
    #expect(
      try await commands.finalize(mediaID: "m1", originalMD5: "0f1e", owner: owner)
        == .pending(checkAfterSeconds: 5))
    await #expect(throws: (any Error).self) {
      try await commands.initialize(
        totalBytes: 1, mediaType: "image/png", category: "tweet_image", owner: owner)
    }
    #expect(await transport.sent.count == 3)
    // Not reviewed: another media type or category, and STATUS.
    await #expect(throws: (any Error).self) {
      try await commands.initialize(
        totalBytes: 1, mediaType: "video/mp4", category: "tweet_image", owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await commands.initialize(
        totalBytes: 1, mediaType: "image/png", category: "tweet_video", owner: owner)
    }
    await #expect(throws: PublishingError.unavailable) {
      try await commands.status(mediaID: "m1", owner: owner)
    }
    #expect(await transport.sent.count == 3)
    let untouched = ScriptedTransport([])
    await #expect(throws: PublishingError.unavailable) {
      try await self.commands(f.service, untouched, catalog: nil)
        .initialize(totalBytes: 1, mediaType: "image/png", category: "tweet_image", owner: owner)
    }
    #expect(await untouched.sent.isEmpty)
  }

}
