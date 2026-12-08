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

@MainActor struct PostMutationTests {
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

  private static func fixture(_ name: String) throws -> (contractID: String, body: Data) {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/PostWrites"))
    let object = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let payload = try #require(object["payload"])
    let contractID = try #require(object["contractID"] as? String)
    return (contractID, try JSONSerialization.data(withJSONObject: payload))
  }

  /// The action and direction a fixture's name records.
  private static func write(_ name: String) -> (PostAction, Bool) {
    let action: PostAction =
      name.contains("favorite") ? .like : name.contains("retweet") ? .repost : .bookmark
    return (action, !name.hasPrefix("un"))
  }

  private func mutations(
    _ service: AccountService, _ transport: ScriptedTransport,
    report: ProbeReporter? = nil
  ) throws -> LivePostMutations {
    LivePostMutations(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches())), report: report),
      catalog: ReviewedMutationCatalog()
    )
  }

  /// Every recorded answer confirms its write, and the request is the reviewed one: a GraphQL
  /// POST of queryId and the post's ID only, with the web token, CSRF and a transaction ID.
  @Test(arguments: [
    "favorite-roost-1", "favorite-roost-2", "unfavorite-roost-1", "unfavorite-web",
    "retweet-roost-1", "retweet-roost-2", "unretweet-roost-1", "unretweet-roost-2",
    "unretweet-web", "bookmark-roost-1", "bookmark-roost-2", "unbookmark-roost-1",
    "unbookmark-web",
  ])
  func recordedWritesAreConfirmed(_ name: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let (contractID, body) = try Self.fixture(name)
    let record = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == contractID })
    let url = try #require(record.baseURL)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: body)])
    let reports = Mutex<[PostMutationReport]>([])
    let (action, desired) = Self.write(name)
    let outcome = try await mutations(f.service, transport) { report in
      guard let report = report as? PostMutationReport else { return }
      reports.withLock { $0.append(report) }
    }.perform(
      action, desired: desired, post: PostIdentity(postID: "1790000000000000001"), owner: owner)
    #expect(outcome == .applied)
    let sent = try #require(await transport.sent.first)
    #expect(sent.httpMethod == "POST" && sent.url == url)
    let variable = try #require(record.requestVariables.first)
    let bodyData = try #require(sent.httpBody)
    let sentBody = try #require(
      try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
    #expect(Set(sentBody.keys) == ["queryId", "variables"])
    #expect(sentBody["queryId"] as? String == record.operationID)
    #expect(sentBody["variables"] as? [String: String] == [variable: "1790000000000000001"])
    #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    #expect(sent.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(sent.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-m1-POST")
    #expect(reports.withLock { $0.map(\.outcome) } == ["committed"])
  }

  /// Code 139 means "already so" only for a like or a bookmark being turned on, where X was seen
  /// sending it; for every other write it stays an error.
  @Test(arguments: [
    ("favorite-already", true), ("bookmark-already", true), ("unfavorite-139", false),
    ("retweet-139", false), ("unbookmark-139", false),
  ])
  func onlyObservedCodesMeanAlreadySo(_ name: String, satisfied: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let (contractID, body) = try Self.fixture(name)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == contractID }?.baseURL)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: body)])
    let mutations = try mutations(f.service, transport)
    let (action, desired) = Self.write(name)
    let post = PostIdentity(postID: "1790000000000000001")
    if satisfied {
      #expect(
        try await mutations.perform(action, desired: desired, post: post, owner: owner)
          == .alreadySatisfied)
    } else {
      await #expect(throws: (any Error).self) {
        try await mutations.perform(action, desired: desired, post: post, owner: owner)
      }
    }
  }

  /// Once a write reaches the transport, only X's service codes refuse it: a timeout, a lost
  /// connection, a cancellation or an answer without the confirming root leave its result
  /// unknown, and nothing is sent a second time.
  @Test func aSentWriteWithoutAConfirmingAnswerIsUnknown() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let post = PostIdentity(postID: "1790000000000000001")
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == ReviewedMutationCatalog.contractID(.repost, desired: true)
      }?.baseURL)
    let lost: [Result<NetworkResponse, any Error>] = [
      .failure(URLError(.timedOut)), .failure(URLError(.networkConnectionLost)),
      .failure(URLError(.cancelled)),
      .success(NetworkResponse(url: url, status: 200, body: Data(#"{"data":{}}"#.utf8))),
    ]
    for answer in lost {
      let transport = ScriptedTransport(results: [answer])
      await #expect(throws: MutationOutcomeUnknown.self) {
        try await mutations(f.service, transport).perform(
          .repost, desired: true, post: post, owner: owner)
      }
      #expect(await transport.sent.count == 1)
    }
    // Service codes are X's refusal, and stay one.
    let (contractID, body) = try Self.fixture("retweet-139")
    let refusedURL = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == contractID }?.baseURL)
    let refused = ScriptedTransport([NetworkResponse(url: refusedURL, status: 200, body: body)])
    do {
      _ = try await mutations(f.service, refused).perform(
        .repost, desired: true, post: post, owner: owner)
      Issue.record("A refused repost was confirmed")
    } catch {
      #expect(!(error is MutationOutcomeUnknown))
    }
  }

  /// Without web client material, a transaction ID generator or a reviewed record nothing is
  /// sent and the write is unavailable.
  @Test func writesWithoutTheirPrerequisitesAreNotSent() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let untouched = ScriptedTransport([])
    let transactions = BrowserMaterialCache(
      generator: SyntheticTransactions(fetches: MaterialFetches()))
    for unusable in [
      LivePostMutations(
        context: LiveRequestContext(
          service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
          webClient: nil, transactions: transactions),
        catalog: ReviewedMutationCatalog()
      ),
      LivePostMutations(
        context: LiveRequestContext(
          service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
          webClient: Material(), transactions: nil),
        catalog: ReviewedMutationCatalog()
      ),
      LivePostMutations(
        context: LiveRequestContext(
          service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
          webClient: Material(), transactions: transactions),
        catalog: nil
      ),
    ] {
      for action in PostAction.allCases {
        await #expect(throws: PostMutationError.unavailable) {
          try await unusable.perform(
            action, desired: true, post: PostIdentity(postID: "1"), owner: owner)
        }
      }
    }
    #expect(await untouched.sent.isEmpty)
  }
}

/// New posts, replies, quotes and deletions through the account's request context: the reviewed
/// requests, the recorded answers, and what is never sent.
@MainActor struct FollowingTests {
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

  /// The fixture's answer and the user it names (each fixture has its own redacted ID).
  private static func fixture(_ name: String) throws -> (body: Data, user: String?) {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/Following"))
    let object = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let payload = try #require(object["payload"] as? [String: Any])
    return (try JSONSerialization.data(withJSONObject: payload), payload["id_str"] as? String)
  }

  private func following(_ service: AccountService, _ transport: ScriptedTransport) throws
    -> LiveFollowing
  {
    LiveFollowing(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedFollowCatalog()
    )
  }

  /// Every recorded answer confirms its change for the user it names, although the answer shows
  /// the user as it was before; the request is the reviewed form with only the user's ID added.
  @Test(arguments: [
    ("follow-roost-1", true), ("follow-roost-2", true), ("follow-web", true),
    ("unfollow-roost-1", false), ("unfollow-web", false),
  ])
  func recordedAnswersConfirmTheirUser(_ name: String, desired: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let (body, user) = try Self.fixture(name)
    let target = UserIdentity(userID: try #require(user))
    let record = try #require(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == (desired ? "X-REST-09" : "X-REST-10")
      })
    let url = try #require(record.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: body),
      NetworkResponse(url: url, status: 200, body: body),
    ])
    let following = try following(f.service, transport)
    #expect(try await following.setFollowing(desired, user: target, owner: owner) == .applied)
    // The same answer for another user does not confirm anything.
    await #expect(throws: (any Error).self) {
      try await following.setFollowing(desired, user: UserIdentity(userID: "42"), owner: owner)
    }
    let sent = try #require(await transport.sent.first)
    #expect(sent.httpMethod == "POST" && sent.url?.host() == "x.com")
    #expect(
      sent.url?.path() == "/i/api/1.1/friendships/" + (desired ? "create" : "destroy") + ".json")
    #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
    #expect(sent.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-m1-POST")
    let form = try FormEncoder.decode(String(decoding: try #require(sent.httpBody), as: UTF8.self))
    #expect(form.count == 13)
    #expect(form.first { $0.name == "user_id" }?.value == target.userID)
    #expect(form.first { $0.name == "skip_status" }?.value == "1")
  }

  @Test func errorsAndMissingPrerequisitesDoNotConfirm() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "X-REST-10" }?.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: try Self.fixture("unfollow-error").body)
    ])
    await #expect(throws: (any Error).self) {
      try await following(f.service, transport).setFollowing(
        false, user: UserIdentity(userID: "42"), owner: owner)
    }
    let untouched = ScriptedTransport([])
    let unusable = LiveFollowing(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: nil
    )
    await #expect(throws: PublishingError.unavailable) {
      try await unusable.setFollowing(true, user: UserIdentity(userID: "42"), owner: owner)
    }
    // The account never follows itself.
    await #expect(throws: PublishingError.unavailable) {
      try await following(f.service, untouched).setFollowing(
        true, user: UserIdentity(userID: owner.id.userID), owner: owner)
    }
    #expect(await untouched.sent.isEmpty)
  }
}

/// Pinning communities through the account's request context: the reviewed requests, the
/// recorded answers, and what is never sent.
@MainActor struct PinningTests {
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

  private static func fixture(_ name: String) throws -> Data {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/Pinning"))
    let object = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    return try JSONSerialization.data(withJSONObject: try #require(object["payload"]))
  }

  private func pinning(_ service: AccountService, _ transport: ScriptedTransport) throws
    -> LivePinning
  {
    LivePinning(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedPinningCatalog()
    )
  }

  private func body(_ request: URLRequest?) throws -> [String: Any] {
    let data = try #require(request?.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  /// Every recorded pin answer confirms; the request carries only the community as a
  /// `Community` item (a list as a `List` item), the reviewed features and queryId.
  @Test(arguments: [
    ("pin-web", PinnedTimelineTarget.community("1508")), ("pin-web-again", .community("1508")),
    ("pin-roost-1", .community("1508")), ("pin-roost-2", .community("1508")),
    ("pin-roost-3", .community("1508")), ("pin-list-web", .list("1776")),
    ("pin-list-roost-1", .list("1776")), ("pin-list-roost-2", .list("1776")),
  ])
  func recordedPinsConfirm(_ name: String, _ target: PinnedTimelineTarget) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-378" })
    let url = try #require(record.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: try Self.fixture(name))
    ])
    try await pinning(f.service, transport).pin(target, owner: owner)
    let object = try body(await transport.sent.first)
    #expect(Set(object.keys) == ["features", "queryId", "variables"])
    #expect(object["queryId"] as? String == record.operationID)
    let item: [String: String] =
      switch target {
      case .community(let id): ["id": id, "pinned_timeline_type": "Community"]
      case .list(let id): ["id": id, "pinned_timeline_type": "List"]
      case .tag(let id): ["id": id, "pinned_timeline_type": "Tag"]
      }
    #expect((object["variables"] as? [String: [String: String]]) == ["pinnedTimelineItem": item])
  }

  @Test(arguments: ["topic-update-web", "topic-update-native"])
  func topicSetUsesStringIdentityAndConfirmsEveryReturnedItem(_ name: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql154Web2))
    let url = try #require(record.baseURL)
    let raw = try Self.fixture(name)
    let response = try JSONDecoder().decode(JSONValue.self, from: raw)
    let tag = try #require(
      response.at(["data", "update_pinned_timelines", "pinned_timelines"])?.arrayValue?.first?.at([
        "tag"
      ])?.stringValue)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: raw)])
    try await pinning(f.service, transport).setPinned([.tag(tag)], owner: owner)
    let request = try body(await transport.sent.first)
    let items = try #require(
      (request["variables"] as? [String: Any])?["pinnedTimelineItems"] as? [[String: String]])
    #expect(items == [["id": "0", "str_id": tag, "pinned_timeline_type": "Tag"]])
    let mixed = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: try Self.fixture("topic-update-mixed"))
    ])
    try await pinning(f.service, mixed).setPinned(
      [.tag("synthetic-ai"), .list("synthetic-list")], owner: owner)
    let wrong = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: try Self.fixture("topic-update-wrong"))
    ])
    await #expect(throws: (any Error).self) {
      try await pinning(f.service, wrong).setPinned([.tag("synthetic-ai")], owner: owner)
    }
    let untouched = ScriptedTransport([])
    await #expect(throws: PublishingError.unavailable) {
      try await pinning(f.service, untouched).pin(.tag("synthetic-ai"), owner: owner)
    }
    #expect(await untouched.sent.isEmpty)
  }

  /// An answer that is not X's success result does not confirm a pin.
  @Test func aPinWithoutTheSuccessResultIsNotConfirmed() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-378" }?.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(
        url: url, status: 200,
        body: Data(#"{"data":{"pin_timeline":{"__typename":"PinTimelineFailure"}}}"#.utf8))
    ])
    await #expect(throws: (any Error).self) {
      try await pinning(f.service, transport).pin(.list("1776"), owner: owner)
    }
  }

  @Test func wholeSetEchoMustMatchEveryIdentityTypeAndPosition() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-154" }?.baseURL)
    let list: [String: Any] = ["__typename": "ListPinnedTimeline", "list": ["id_str": "7"]]
    let community: [String: Any] = [
      "__typename": "CommunityPinnedTimeline", "community_results": ["result": ["id_str": "1"]],
    ]
    let replies: [[[String: Any]]] = [
      [list, community], [community, list], [list], [list, list],
      [["__typename": "UnknownPinnedTimeline"], community],
      [["__typename": "ListPinnedTimeline", "list": [:]], community],
    ]
    let transport = ScriptedTransport(
      try replies.map {
        NetworkResponse(
          url: url, status: 200,
          body: try JSONSerialization.data(withJSONObject: [
            "data": ["update_pinned_timelines": ["pinned_timelines": $0]]
          ]))
      })
    let pinning = try pinning(f.service, transport)
    try await pinning.setPinned([.list("7"), .community("1")], owner: owner)
    for _ in replies.dropFirst() {
      await #expect(throws: (any Error).self) {
        try await pinning.setPinned([.list("7"), .community("1")], owner: owner)
      }
    }
    let variables = try #require(
      try body(await transport.sent.first)["variables"] as? [String: Any])
    #expect(
      (variables["pinnedTimelineItems"] as? [[String: String]]) == [
        ["id": "7", "pinned_timeline_type": "List"],
        ["id": "1", "pinned_timeline_type": "Community"],
      ])
    await #expect(throws: PublishingError.rejected) {
      try await pinning.setPinned([.list("7"), .list("7")], owner: owner)
    }
    #expect(await transport.sent.count == replies.count)
  }

  /// The pinned set is replaced with the lists and communities that stay; recorded answers
  /// confirm (the list answer with code 214 on its banner alone), a business error does not,
  /// nor does code 214 anywhere else.
  @Test func pinnedSetsAreReplacedAndConfirmedByTheirSet() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-154" }?.baseURL)
    let transport = ScriptedTransport(
      try [
        "unpin-web", "unpin-roost-1", "update-list-web", "update-roost-1", "update-list-roost-1",
        "update-error",
      ].map {
        NetworkResponse(url: url, status: 200, body: try Self.fixture($0))
      } + [
        NetworkResponse(
          url: url, status: 200,
          body: Data(
            #"{"data":{"update_pinned_timelines":{"pinned_timelines":[]}},"errors":[{"code":214,"path":["update_pinned_timelines","pinned_timelines",0,"list","name"]}]}"#
              .utf8))
      ])
    let pinning = try pinning(f.service, transport)
    try await pinning.setPinned([], owner: owner)
    try await pinning.setPinned([], owner: owner)
    try await pinning.setPinned([.list("synthetic-e7ac974696fad9a0a63d669c")], owner: owner)
    try await pinning.setPinned([.community("synthetic-3e2608df30692ca6c7a9777d")], owner: owner)
    try await pinning.setPinned([.list("synthetic-89364f0976026d3e73522d0b")], owner: owner)
    await #expect(throws: (any Error).self) {
      try await pinning.setPinned([], owner: owner)
    }
    // An error on one pinned list's name does not undo the confirmed set.
    try await pinning.setPinned([], owner: owner)
    let sent = await transport.sent
    let second = try #require(try body(sent[1])["variables"] as? [String: Any])
    #expect((second["pinnedTimelineItems"] as? [[String: String]]) == [])
    let third = try #require(try body(sent[2])["variables"] as? [String: Any])
    #expect(
      (third["pinnedTimelineItems"] as? [[String: String]])
        == [["id": "synthetic-e7ac974696fad9a0a63d669c", "pinned_timeline_type": "List"]])
    let untouched = ScriptedTransport([])
    let unusable = LivePinning(
      context: LiveRequestContext(
        service: f.service, pipeline: try self.pipeline(untouched),
        challenges: ChallengeCoordinator(), webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: nil
    )
    await #expect(throws: PublishingError.unavailable) {
      try await unusable.pin(.community("1"), owner: owner)
    }
    #expect(await untouched.sent.isEmpty)
  }
}

/// Following lists (RWEB-013 / RWEB-014) through the account's request context: the recorded
/// answers, what confirms a change and what happens without its prerequisites.
@MainActor struct ListFollowingTests {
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

  private func following(_ service: AccountService, _ transport: ScriptedTransport) throws
    -> LiveListFollowing
  {
    LiveListFollowing(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedListFollowCatalog()
    )
  }

  /// The fixture's answer and the list it names (each fixture has its own redacted ID).
  private static func fixture(_ name: String, root: String) throws -> (Data, String) {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/ListFollowing"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let payload = try #require(fixture.at(["payload"]))
    let list = try #require(payload.at(["data", root, "id_str"])?.stringValue)
    return (try JSONEncoder().encode(payload), list)
  }

  @Test(arguments: [
    ("follow-web", true, "RWEB-013", "list_subscribe_v3"),
    ("follow-roost-1", true, "RWEB-013", "list_subscribe_v3"),
    ("follow-roost-2", true, "RWEB-013", "list_subscribe_v3"),
    ("unfollow-web", false, "RWEB-014", "list"),
    ("unfollow-roost-1", false, "RWEB-014", "list"),
    ("unfollow-roost-2", false, "RWEB-014", "list"),
  ])
  func recordedChangesConfirm(_ name: String, _ desired: Bool, _ contract: String, _ root: String)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(EndpointRegistry.bundled.reviewed.first { $0.contractID == contract })
    let (body, list) = try Self.fixture(name, root: root)
    let transport = ScriptedTransport([
      NetworkResponse(url: try #require(record.baseURL), status: 200, body: body)
    ])
    // The web client's answers carry error 214 on the list's banner and still confirm.
    try await following(f.service, transport).setFollowing(desired, list: list, owner: owner)
    let request = try #require(await transport.sent.first)
    let sentBody = try #require(request.httpBody)
    let object = try #require(try JSONSerialization.jsonObject(with: sentBody) as? [String: Any])
    #expect(Set(object.keys) == ["features", "queryId", "variables"])
    #expect(object["queryId"] as? String == record.operationID)
    #expect((object["variables"] as? [String: String]) == ["listId": list])
    #expect(request.httpMethod == "POST")
  }

  /// Another list, the other state or an error about the whole request does not confirm; an
  /// error on a field inside the confirmed list (its name or banner) does not undo it.
  @Test func onlyTheListAskedForInTheStateAskedForConfirms() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "RWEB-013" }?.baseURL)
    let answers = [
      #"{"data":{"list_subscribe_v3":{"id_str":"other","following":true}}}"#,
      #"{"data":{"list_subscribe_v3":{"id_str":"7001","following":false}}}"#,
      #"{"data":{"list_subscribe_v3":{"id_str":"7001","following":true}},"errors":[{"code":214}]}"#,
      #"{"data":{"list_subscribe_v3":{"id_str":"7001","following":true}},"errors":[{"code":214,"path":["list_subscribe_v3","name"]}]}"#,
      #"{"data":{"list_subscribe_v3":{"id_str":"7001","following":true}},"errors":[{"code":214,"path":["list_subscribe_v3","default_banner_media_results","result"]}]}"#,
    ]
    let transport = ScriptedTransport(
      answers.map { NetworkResponse(url: url, status: 200, body: Data($0.utf8)) })
    let following = try following(f.service, transport)
    for _ in 0..<3 {
      await #expect(throws: (any Error).self) {
        try await following.setFollowing(true, list: "7001", owner: owner)
      }
    }
    try await following.setFollowing(true, list: "7001", owner: owner)
    try await following.setFollowing(true, list: "7001", owner: owner)
    let untouched = ScriptedTransport([])
    let unusable = LiveListFollowing(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: nil
    )
    await #expect(throws: PublishingError.unavailable) {
      try await unusable.setFollowing(true, list: "7001", owner: owner)
    }
    #expect(await untouched.sent.isEmpty)
  }
}

/// Joining and leaving communities (RWEB-016 / RWEB-017) through the account's request
/// context: the recorded answers, what confirms a change and what happens without its
/// prerequisites.
@MainActor struct CommunityMembershipTests {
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

  private func membership(_ service: AccountService, _ transport: ScriptedTransport) throws
    -> LiveCommunityMembership
  {
    LiveCommunityMembership(
      context: LiveRequestContext(
        service: service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedCommunityMembershipCatalog()
    )
  }

  /// The fixture's answer and the community it names (each fixture has its own redacted ID).
  private static func fixture(_ name: String, root: String) throws -> (Data, String) {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/CommunityMembership"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let payload = try #require(fixture.at(["payload"]))
    let community = try #require(payload.at(["data", root, "id_str"])?.stringValue)
    return (try JSONEncoder().encode(payload), community)
  }

  @Test(arguments: [
    ("join-web", true, "RWEB-016", "community_join"),
    ("join-roost-1", true, "RWEB-016", "community_join"),
    ("join-roost-2", true, "RWEB-016", "community_join"),
    ("leave-web", false, "RWEB-017", "community_leave"),
    ("leave-roost-1", false, "RWEB-017", "community_leave"),
    ("leave-roost-2", false, "RWEB-017", "community_leave"),
  ])
  func recordedChangesConfirm(_ name: String, _ desired: Bool, _ contract: String, _ root: String)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(EndpointRegistry.bundled.reviewed.first { $0.contractID == contract })
    let (body, community) = try Self.fixture(name, root: root)
    let transport = ScriptedTransport([
      NetworkResponse(url: try #require(record.baseURL), status: 200, body: body)
    ])
    try await membership(f.service, transport).setMember(
      desired, community: community, owner: owner)
    let request = try #require(await transport.sent.first)
    let sentBody = try #require(request.httpBody)
    let object = try #require(try JSONSerialization.jsonObject(with: sentBody) as? [String: Any])
    #expect(Set(object.keys) == ["features", "queryId", "variables"])
    #expect(object["queryId"] as? String == record.operationID)
    #expect((object["variables"] as? [String: String]) == ["communityId": community])
    #expect(request.httpMethod == "POST")
  }

  /// Another community or a role other than the one asked for does not confirm; a moderator's
  /// or admin's role does, and an error on a field inside the answer does not undo it.
  @Test func onlyTheCommunityAskedForWithTheRoleAskedForConfirms() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "RWEB-016" }?.baseURL)
    let answers = [
      #"{"data":{"community_join":{"id_str":"other","role":"Member"}}}"#,
      #"{"data":{"community_join":{"id_str":"6001","role":"NonMember"}}}"#,
      #"{"data":{"community_join":{"id_str":"6001","role":"Moderator"}}}"#,
      #"{"data":{"community_join":{"id_str":"6001","role":"Member"}},"errors":[{"code":214,"path":["community_join","default_banner_media_results"]}]}"#,
      #"{"data":{"community_join":{"id_str":"6001","role":"Member"}}}"#,
    ]
    let transport = ScriptedTransport(
      answers.map { NetworkResponse(url: url, status: 200, body: Data($0.utf8)) })
    let membership = try membership(f.service, transport)
    for _ in 0..<2 {
      await #expect(throws: (any Error).self) {
        try await membership.setMember(true, community: "6001", owner: owner)
      }
    }
    for _ in 0..<3 { try await membership.setMember(true, community: "6001", owner: owner) }
    let untouched = ScriptedTransport([])
    let unusable = LiveCommunityMembership(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: nil
    )
    await #expect(throws: PublishingError.unavailable) {
      try await unusable.setMember(true, community: "6001", owner: owner)
    }
    #expect(await untouched.sent.isEmpty)
  }
}

/// Photo uploads (X-MEDIA-01) through the account's request context: each step's request as the
/// review describes it, the recorded answers and what confirms a step.
@MainActor struct UserActionPipelineTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }
  private func setup(
    _ f: Fixture, transport: ScriptedTransport, root: URL, production: Bool = false
  ) throws
    -> (LiveUserActions, TimelineStore)
  {
    let clock = MonotonicRequestClock()
    let scheduler = try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock)
    let pipeline =
      production
      ? RequestPipeline(
        transport: transport, scheduler: scheduler, clock: clock)
      : RequestPipeline(
        transport: transport, scheduler: scheduler,
        clock: clock, gate: OpenGate(), random: { 0.5 })
    let challenges = ChallengeCoordinator()
    let transactions = BrowserMaterialCache(
      generator: SyntheticTransactions(fetches: MaterialFetches()))
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: LiveTimelineDataSource(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline, challenges: challenges, webClient: Material(),
          transactions: transactions),
        catalog: ReviewedTimelineCatalog()
      ))
    return (
      LiveUserActions(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline, webClient: Material(), transactions: transactions),
        reader: reader
      ), store
    )
  }
  private func lookup(user: String, field: String, value: Bool?) throws -> NetworkResponse {
    var relationships: [String: Any] = ["following": false, "followed_by": false]
    if let value { relationships[field] = value }
    let body: [String: Any] = [
      "data": [
        "user": [
          "result": [
            "__typename": "User",
            "rest_id": user, "core": ["name": "SYNTHETIC User", "screen_name": "SYNTHETIC_handle"],
            "relationship_perspectives": relationships,
          ]
        ]
      ]
    ]
    return NetworkResponse(
      url: try #require(EndpointRegistry.bundled.reviewed(.xgql438Web1)?.baseURL),
      status: 200, body: try JSONSerialization.data(withJSONObject: body))
  }
  private func fixtureName(_ action: UserAction, channel: String) throws -> String {
    let names: [UserAction: [String: String]] = [
      .block: ["web": "block-web", "roost": "block-roost", "error": "block-error"],
      .unblock: ["web": "unblock-web", "roost": "unblock-roost", "error": "unblock-error"],
      .mute: ["web": "mute-web", "roost": "mute-roost", "error": "mute-error"],
      .unmute: ["web": "unmute-web", "roost": "unmute-roost", "error": "unmute-error"],
    ]
    return try #require(names[action]?[channel])
  }
  private func fixture(_ action: UserAction, channel: String = "web") throws -> (Data, String, URL)
  {
    let url = try #require(
      Bundle.module.url(
        forResource: try fixtureName(action, channel: channel),
        withExtension: "json", subdirectory: "Fixtures/UserActions"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let target = try #require(data.at(["id_str"])?.stringValue)
    let endpointID = try #require(EndpointID(rawValue: action.contractID + ".web.1"))
    let endpoint = try #require(
      EndpointRegistry.bundled.reviewed(endpointID)?.baseURL)
    return (try JSONEncoder().encode(data), target, endpoint)
  }

  @Test(arguments: UserAction.allCases, ["web", "roost"])
  func acknowledgementAloneConfirmsTheAction(_ action: UserAction, channel: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (body, target, url) = try fixture(action, channel: channel)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: body)])
    let (performer, store) = try setup(f, transport: transport, root: root, production: true)
    await store.synchronizeAccount(owner)
    let result = try await performer.change(
      action, user: UserIdentity(userID: target), owner: owner)
    #expect(result.relationship.fields[action.field] == action.desired)
    #expect(result.cacheSaved)
    let sent = await transport.sent
    // One write and nothing else: no read before it and no read-back after it.
    #expect(sent.count == 1 && sent[0].httpMethod == "POST")
    #expect(sent[0].url?.query == nil)
    let form = try FormEncoder.decode(
      String(decoding: try #require(sent[0].httpBody), as: UTF8.self))
    #expect(form.count == 1 && form[0].name == "user_id" && form[0].value == target)
    #expect(sent[0].value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-m1-POST")
    #expect(
      await store.relationship(account: owner.id, user: UserIdentity(userID: target))?.fields[
        action.field] == action.desired)
  }

  @Test func anAcknowledgementForAnotherUserNeverConfirmsOrRetries() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, target, url) = try fixture(.mute)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: Data(#"{"id_str":"another-user"}"#.utf8))
    ])
    let (performer, store) = try setup(f, transport: transport, root: root)
    await store.synchronizeAccount(owner)
    await #expect(throws: (any Error).self) {
      try await performer.change(.mute, user: UserIdentity(userID: target), owner: owner)
    }
    #expect(await transport.sent.map(\.httpMethod) == ["POST"])
    #expect(
      await store.relationship(account: owner.id, user: UserIdentity(userID: target))?.fields[
        .muted] == nil)
  }

  @Test(arguments: UserAction.allCases)
  func serviceErrorsNeverAcknowledgeOrChangeTheRelationship(_ action: UserAction) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, target, url) = try fixture(action)
    let file = try #require(
      Bundle.module.url(
        forResource: try fixtureName(action, channel: "error"),
        withExtension: "json", subdirectory: "Fixtures/UserActions"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    let error = try #require(fixture.at(["payload", "data"]))
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: try JSONEncoder().encode(error))
    ])
    let (performer, store) = try setup(f, transport: transport, root: root)
    await #expect(throws: (any Error).self) {
      try await performer.change(action, user: UserIdentity(userID: target), owner: owner)
    }
    #expect(await transport.sent.map(\.httpMethod) == ["POST"])
    #expect(
      await store.relationship(account: owner.id, user: UserIdentity(userID: target))?.fields[
        action.field] == nil)
  }

  @Test(arguments: [true, false])
  func missingFreshFieldCannotInheritCachedState(_ cached: Bool)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, target, _) = try fixture(.mute)
    let user = UserIdentity(userID: target)
    let transport = ScriptedTransport([try lookup(user: target, field: "muting", value: nil)])
    let (performer, store) = try setup(f, transport: transport, root: root)
    await store.synchronizeAccount(owner)
    try await commitRelationships(
      [
        RelationshipPatch(
          account: owner.id, user: user,
          fetchedAt: Date(), fields: [.muted: .value(cached)])
      ], store: store, account: owner)
    let result = try await performer.refresh(user: user, owner: owner)
    #expect(result.relationship.fields[.muted] == nil)
    let sent = await transport.sent
    #expect(sent.count == 1 && sent.allSatisfy { $0.httpMethod == "GET" })
  }

  @Test func ownAccountAndSupersededOwnerSendNothing() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = ScriptedTransport([])
    let (performer, _) = try setup(f, transport: transport, root: root)
    await #expect(throws: UserActionError.unavailable) {
      try await performer.change(.block, user: UserIdentity(userID: owner.id.userID), owner: owner)
    }
    let stale = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    await #expect(throws: (any Error).self) {
      try await performer.change(.mute, user: UserIdentity(userID: "other-user"), owner: stale)
    }
    #expect(await transport.sent.isEmpty)
  }
}

@MainActor struct CommunityJoinRequestPipelineTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }

  private actor EffectTransport: HTTPTransport {
    let response: NetworkResponse
    let effect: @Sendable () async throws -> Void
    private(set) var count = 0
    init(response: NetworkResponse, effect: @escaping @Sendable () async throws -> Void) {
      self.response = response
      self.effect = effect
    }
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      count += 1
      try await effect()
      return response
    }
  }

  private func fixture() throws -> (NetworkResponse, String) {
    let url = try #require(
      Bundle.module.url(
        forResource: "request-web", withExtension: "json",
        subdirectory: "Fixtures/CommunityApproval"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let payload = try #require(fixture.at(["payload"]))
    let id = try #require(
      payload.at([
        "data", "community_join_request_create", "user_relationship",
        "community_results", "result", "id_str",
      ])?.stringValue)
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb020Web1))
    return (
      NetworkResponse(
        url: try #require(record.baseURL), status: 200,
        body: try JSONEncoder().encode(payload)), id
    )
  }

  private func changer(_ service: AccountService, transport: any HTTPTransport) throws
    -> LiveCommunityMembership
  {
    let scheduler = try RequestScheduler()
    let pipeline =
      RequestPipeline(transport: transport, scheduler: scheduler)
    return LiveCommunityMembership(
      context: LiveRequestContext(
        service: service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedCommunityMembershipCatalog()
    )
  }

  @Test
  func officialPendingConfirmsOnceAndGateMatchesAvailability() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let (response, community) = try fixture()
    let transport = ScriptedTransport([response])
    let live = try changer(f.service, transport: transport)
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb020Web1))
    let enabled = (try? EndpointRegistry.bundled.require(record.key)) != nil
    #expect(live.requestsAvailable == enabled)
    if !enabled {
      await #expect(throws: PublishingError.unavailable) {
        try await live.requestToJoin(answer: "", community: community, owner: owner)
      }
      #expect(await transport.sent.isEmpty)
      return
    }
    try await live.requestToJoin(answer: "", community: community, owner: owner)
    #expect(await transport.sent.count == 1)
    let request = try #require(await transport.sent.first)
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    #expect(Set(try #require(body.objectValue).keys) == ["features", "queryId", "variables"])
    #expect(
      body.at(["variables"])?.objectValue == [
        "answer": .string(""), "communityId": .string(community),
      ])
    #expect(body.at(["features"])?.objectValue == record.features)
    #expect(body.at(["queryId"])?.stringValue == record.operationID)
    #expect(request.httpMethod == "POST")
    #expect(request.url == record.baseURL)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    #expect(request.value(forHTTPHeaderField: "x-csrf-token") != nil)
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") != nil)
  }

  @Test func positiveHTTPWithServiceErrorNeverConfirmsOrRetries() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let (response, _) = try fixture()
    let fixtureURL = try #require(
      Bundle.module.url(
        forResource: "request-error",
        withExtension: "json", subdirectory: "Fixtures/CommunityApproval"))
    let stored = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fixtureURL))
    let payload = try #require(stored.at(["payload"]))
    let transport = ScriptedTransport([
      NetworkResponse(
        url: response.url, status: 200,
        body: try JSONEncoder().encode(payload))
    ])
    await #expect(throws: (any Error).self) {
      try await changer(f.service, transport: transport)
        .requestToJoin(answer: "", community: "synthetic-community-target", owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }

  @Test(arguments: [false, true])
  func replacedSessionCannotCommitButACookieRotationCan(rotatingCredentials: Bool)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let (response, community) = try fixture()
    let service = f.service
    let candidate = try f.candidate("100001")
    let transport = EffectTransport(response: response) {
      if rotatingCredentials {
        let request = try await service.beginRequest(owner: owner)
        try await service.commitCookies(
          [CookieRecord(name: "ct0", value: "SYNTHETIC-ROTATED", domain: ".x.com")],
          from: URL(string: "https://x.com/home")!, request: request)
        await service.finishRequest(request)
      } else {
        let lease = try await service.beginLogin()
        try await service.completeLogin(candidate, lease: lease)
      }
    }
    if rotatingCredentials {
      try await changer(service, transport: transport)
        .requestToJoin(answer: "", community: community, owner: owner)
      #expect(await transport.count == 1)
      return
    }
    await #expect(throws: (any Error).self) {
      try await changer(service, transport: transport)
        .requestToJoin(answer: "", community: community, owner: owner)
    }
    #expect(await transport.count == 1)
  }
}
