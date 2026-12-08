import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct PostAppearanceRestrictionTests {
  @Test(
    arguments: ["home", "list", "search", "detail", "bookmark-server", "bookmark-local"],
    [false, true])
  func lateRepostRestrictionsInvalidateRootAndQuoteExportsBeforeAnyAssetRequest(
    _ entrance: String, _ first: Bool
  ) async throws {
    for quote in [false, true] {
      for kind in ["limited", "warning", "sensitive"] {
        let s = try await AppearanceTestSystem.make(entrance: entrance)
        defer { s.base.base.close() }
        let before = try await s.load(kind: "ordinary", first: first, quote: quote)
        let captured = PostImageSnapshot(try #require(before.first))
        let after = try await s.load(kind: kind, first: first, quote: quote)
        let owner = s.base.owner
        let validator = MediaAccessValidator(
          store: s.store, settings: { _ in nil },
          validateOwner: {
            guard $0 == owner else { throw OwnershipError.superseded }
          })
        for (affected, snapshot) in [(true, captured), (false, PostImageSnapshot(after[3]))] {
          let loader = AppearanceImageLoader()
          var rejected = false
          do {
            _ = try await PostImageAssetPreparer.prepare(
              snapshot, loader: loader,
              environment: MediaEnvironment(
                isExpensive: false, isConstrained: false, isLowPower: false),
              limits: PostImageExportLimits(),
              validateSources: {
                for source in snapshot.sources {
                  try await validator.imageSource(
                    source.post, owner: owner, includesMedia: source.includesMedia)
                }
              })
          } catch { rejected = true }
          #expect(rejected == affected)
          #expect(await loader.count == (affected ? 0 : 1))
        }
      }
    }
  }

  @Test(arguments: [false, true])
  func mediaDeepLinkSelectsTheRequestedEventAndNeverFallsBackToAnotherAppearance(_ first: Bool)
    async throws
  {
    for kind in ["limited", "warning", "sensitive", "ordinary"] {
      let s = try await AppearanceTestSystem.make(entrance: "detail")
      defer { s.base.base.close() }
      let rows = try await s.loadRows(kind: kind, first: first)
      let selection = TimelinePageView.mediaDeepLinkSelection(
        focalPostID: PostIdentity(postID: "SYNTHETIC-event"), index: 0, rows: rows)
      #expect((selection != nil) == (kind == "ordinary"))
      let original = TimelinePageView.mediaDeepLinkSelection(
        focalPostID: PostIdentity(postID: "SYNTHETIC-original"), index: 0, rows: rows)
      #expect(original != nil)
    }
  }
  @Test(
    arguments: ["home", "list", "search", "detail", "bookmark-server", "bookmark-local"],
    [false, true])
  func quotedRepostUsesItsOriginalAndUnionsRestrictionsWithoutHarmingOtherAppearances(
    _ entrance: String, _ first: Bool
  ) async throws {
    for kind in ["warning", "sensitive", "limited", "original-limited", "ordinary"] {
      let s = try await AppearanceTestSystem.make(entrance: entrance)
      defer { s.base.base.close() }
      let rows = try await s.load(kind: kind, first: first, quote: true)
      #expect(rows.count == 4)
      for (index, row) in rows.enumerated() {
        let quoted = try #require(row.quote)
        let blocked = kind == "original-limited" || (index < 2 && kind == "limited")
        let masked = index < 2 && ["warning", "sensitive"].contains(kind)
        #expect(quoted.available == !blocked)
        #expect(quoted.mediaAccess().isAllowed == (!blocked && !masked))
        #expect(quoted.mediaAccess(revealed: true).isAllowed == !blocked)
        if !blocked {
          #expect(quoted.id == PostIdentity(postID: "SYNTHETIC-original"))
          #expect(quoted.text.map { String($0.characters) } == "SYNTHETIC body SYNTHETIC-original")
        } else {
          #expect(quoted.text == nil)
        }
        let exported = PostImageSnapshot(row)
        #expect(exported.quote?.media.count == (!blocked && !masked ? 1 : 0))
      }
    }
  }

  @Test(arguments: ["notification", "mentions"], [false, true])
  func notificationContextFollowsTheRepostChainAndKeepsUnrelatedOriginals(
    _ entrance: String, _ first: Bool
  )
    async throws
  {
    for kind in ["limited", "original-limited", "ordinary"] {
      let s = try await AppearanceTestSystem.make(entrance: entrance)
      defer { s.base.base.close() }
      let rows = try await s.loadRows(kind: kind, first: first)
      let notes = rows.flatMap(\.children).compactMap {
        if case .notification(let value) = $0.content { value } else { nil }
      }
      #expect(notes.count == 4)
      for (index, note) in notes.enumerated() {
        let blocked = kind == "original-limited" || (index < 2 && kind == "limited")
        #expect((note.contextText == nil) == blocked)
        if !blocked {
          #expect(
            note.contextText.map { String($0.characters) } == "SYNTHETIC body SYNTHETIC-original")
        }
      }
    }
  }
  @Test(
    arguments: ["home", "list", "search", "detail", "bookmark-server", "bookmark-local"],
    [false, true])
  func outerWarningAndSensitivityMaskOnlyTheirRepostAndRevealNeverGrantsExport(
    _ entrance: String, _ first: Bool
  ) async throws {
    for kind in ["warning", "sensitive"] {
      let s = try await AppearanceTestSystem.make(entrance: entrance)
      defer { s.base.base.close() }
      let rows = try await s.load(kind: kind, first: first)
      #expect(rows.count == 4)
      for (index, row) in rows.enumerated() {
        let affected = index < 2
        #expect(row.available && row.text != nil)
        #expect(row.mediaAccess().isMasked == affected)
        #expect(row.mediaAccess(revealed: true).isAllowed)
        #expect(row.mediaAccess(revealed: true).canExport == !affected)
        let snapshot = PostImageSnapshot(row)
        #expect(snapshot.post.media.count == (affected ? 0 : 1))
        let loader = AppearanceImageLoader()
        _ = try await PostImageAssetPreparer.prepare(
          snapshot, loader: loader,
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          limits: PostImageExportLimits())
        #expect(await loader.count == (affected ? 0 : 1))
      }
    }
  }
}

actor AppearanceImageLoader: ImageLoading {
  var count = 0
  func validateAccess(_ access: ImageAccess) throws {}
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    count += 1
    throw ImageLoadError.http(404)
  }
  func preview(_ request: ImageRequest) async throws -> LoadedImage? { nil }
}

@MainActor struct AppearanceTestSystem {
  let base: ProfileServiceTestSystem
  let query: QueryIdentity
  let profile: TimelineRequestProfile
  let source: LiveTimelineDataSource
  let transport: AppearanceTransport
  let store: TimelineStore
  let binding: TimelineBinding
  static func make(entrance: String) async throws -> Self {
    let base = try await ProfileServiceTestSystem.make()
    let kind: TimelineKind =
      switch entrance {
      case "list": .list
      case "search": .search
      case "detail": .post
      case "notification", "mentions": .notifications
      case "bookmark-server", "bookmark-local": .bookmarks
      case "history": .editHistory
      default: .home
      }
    let query = QueryIdentity(
      account: base.owner.id, timeline: kind,
      owner: kind == .notifications || kind == .bookmarks || kind == .home || kind == .search
        ? nil
        : entrance == "history"
          ? "200" : entrance == "detail" ? "SYNTHETIC-event" : "SYNTHETIC-subject",
      child: entrance == "mentions" ? "mentions" : entrance == "bookmark-server" ? "search" : nil,
      sort: entrance == "home" ? "ranked" : "latest",
      filter: entrance == "search" || entrance == "bookmark-server" ? "SYNTHETIC" : "")
    let catalog = ReviewedTimelineCatalog()
    let browser = try #require(base.base.accounts.browserProfile(for: base.owner))
    let profile = try #require(catalog.profile(for: query, browser: browser))
    let transport = AppearanceTransport()
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: base.base.accounts,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let store = TimelineStore(observations: context.observations)
    return Self(
      base: base, query: query, profile: profile,
      source: LiveTimelineDataSource(context: context, catalog: catalog), transport: transport,
      store: store, binding: try await store.bind(slotID: UUID(), query: query, account: base.owner)
    )
  }
  static func warning(_ value: JSONValue) -> JSONValue {
    .object([
      "__typename": .string("TweetWithVisibilityResults"), "tweet": value,
      "mediaVisibilityResults": .object([
        "blurred_image_interstitial": .object([
          "title": .object(["text": .string("SYNTHETIC warning")])
        ])
      ]),
    ])
  }
  static func sensitive(_ value: JSONValue) -> JSONValue {
    var object = value.objectValue ?? [:]
    var legacy = object["legacy"]?.objectValue ?? [:]
    legacy["possibly_sensitive"] = .bool(true)
    object["legacy"] = .object(legacy)
    return .object(object)
  }
  static func video(_ value: JSONValue, allowed: Bool) -> JSONValue {
    var object = value.objectValue ?? [:]
    var legacy = object["legacy"]?.objectValue ?? [:]
    legacy["extended_entities"] = .object([
      "media": .array([
        .object([
          "id_str": .string("SYNTHETIC-photo"), "type": .string("video"),
          "media_url_https": .string("https://example.invalid/preview.png"),
          "allow_download_status": .object(["allow_download": .bool(allowed)]),
          "video_info": .object([
            "variants": .array([
              .object([
                "url": .string("https://example.invalid/video.mp4"),
                "content_type": .string("video/mp4"), "bitrate": .integer(1000),
              ])
            ])
          ]),
        ])
      ])
    ])
    object["legacy"] = .object(legacy)
    return .object(object)
  }
  func load(kind: String, first: Bool, quote: Bool = false) async throws -> [PostRowModel] {
    try await loadRows(kind: kind, first: first, quote: quote).flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { post } else { nil }
    }
  }
  func loadRows(kind: String, first: Bool, quote: Bool = false) async throws -> [TimelineEntryRow] {
    var original = ProfileTimelineWire.tweet(
      "SYNTHETIC-original", author: "SYNTHETIC-creator", media: true)
    if kind.hasPrefix("download-") { original = Self.video(original, allowed: true) }
    let outer = ProfileTimelineWire.tweet(
      "SYNTHETIC-event", author: "SYNTHETIC-actor", original: original, media: true)
    let modified: JSONValue =
      switch kind {
      case "warning": Self.warning(outer)
      case "sensitive": Self.sensitive(outer)
      case "limited": ProfileTimelineWire.restricted(outer)
      case "original-limited":
        ProfileTimelineWire.tweet(
          "SYNTHETIC-event", author: "SYNTHETIC-actor",
          original: ProfileTimelineWire.restricted(original), media: true)
      case "partial":
        ProfileTimelineWire.tweet(
          "SYNTHETIC-event", author: "SYNTHETIC-actor",
          original: ProfileTimelineWire.tweet(
            "SYNTHETIC-original", author: "SYNTHETIC-creator", partial: true),
          partial: true)
      case "download-denied": Self.video(outer, allowed: false)
      case "download-partial":
        ProfileTimelineWire.tweet(
          "SYNTHETIC-event", author: "SYNTHETIC-actor", original: original, partial: true)
      default: outer
      }
    let ordinary = ProfileTimelineWire.tweet(
      "SYNTHETIC-ordinary-event", author: "SYNTHETIC-other", original: original, media: true)
    let raw =
      (["partial", "download-partial"].contains(kind)
        ? [modified, modified] : first ? [modified, outer] : [outer, modified]) + [
        ordinary, original,
      ]
    let values =
      quote
      ? raw.enumerated().map {
        ProfileTimelineWire.tweet(
          "SYNTHETIC-parent-\($0.offset)", author: "SYNTHETIC-parent-author", quote: $0.element)
      } : raw
    var entries = values.enumerated().map { index, value -> JSONValue in
      if query.timeline != .notifications {
        return ProfileTimelineWire.entry("SYNTHETIC-entry-\(index)", tweet: value)
      }
      return .object([
        "entryId": .string("SYNTHETIC-note-\(index)"), "sortIndex": .string("\(100-index)"),
        "content": .object([
          "entryType": .string("TimelineTimelineItem"),
          "itemContent": .object([
            "itemType": .string("TimelineNotification"), "id": .string("SYNTHETIC-note-\(index)"),
            "rich_message": .object(["text": .string("SYNTHETIC notice")]),
            "target_tweets_results": .array([.object(["result": value])]),
          ]),
        ]),
      ])
    }
    if query.timeline == .editHistory {
      let actions = [
        "QuoteTweet", "CopyLink", "Like", "VoteOnPoll", "AddToMoment", "PinToProfile",
        "ShareTweetVia", "React", "Embed", "Retweet", "SendViaDm", "AddToBookmarks",
        "HideCommunityTweet", "Reply", "ViewTweetActivity",
      ]
      func version(_ id: String) -> JSONValue {
        var value =
          (kind == "history-repost"
          ? ProfileTimelineWire.tweet(
            id, author: "SYNTHETIC-history-author", original: original, media: true)
          : ProfileTimelineWire.tweet(id, author: "SYNTHETIC-history-author", quote: outer))
          .objectValue ?? [:]
        value["edit_control"] = .object([
          "edit_tweet_ids": .array([.string("199"), .string("200")])
        ])
        return .object(value)
      }
      let old: JSONValue = .object([
        "__typename": .string("TweetWithVisibilityResults"), "tweet": version("199"),
        "limitedActionResults": .object([
          "limited_actions": .array(actions.map { .object(["action": .string($0)]) })
        ]),
      ])
      let versions = first ? [old, version("200")] : [version("200"), old]
      entries = versions.enumerated().map { index, tweet in
        .object([
          "entryId": .string("SYNTHETIC-history-\(index)"), "sortIndex": .string("\(2-index)"),
          "content": .object([
            "__typename": .string("TimelineTimelineModule"),
            "items": .array([
              .object([
                "entryId": .string("SYNTHETIC-history-child-\(index)"),
                "item": .object(["itemContent": ProfileTimelineWire.item(tweet)]),
              ])
            ]),
          ]),
        ])
      }
    }
    var page = try #require(
      ProfileTimelineWire.page(entries).at(["user", "result", "timeline", "timeline"]))
    if query.timeline == .editHistory {
      page = .object([
        "instructions": .array([
          .object(["__typename": .string("TimelineClearCache")]),
          .object(["__typename": .string("TimelineAddEntries"), "entries": .array(entries)]),
          .object([
            "__typename": .string("TimelineTerminateTimeline"),
            "direction": .string("TopAndBottom"),
          ]),
        ])
      ])
    }
    for key in profile.normalization.timelinePath.reversed() { page = .object([key: page]) }
    var pages = [page]
    if query.timeline == .list {
      let browser = try #require(base.base.accounts.browserProfile(for: base.owner))
      let header = try #require(
        ReviewedTimelineCatalog().profile(
          for: QueryIdentity(account: base.owner.id, timeline: .listHeader, owner: query.owner),
          browser: browser))
      var list: JSONValue = .object([
        "id_str": .string("SYNTHETIC-subject"), "name": .string("SYNTHETIC list"),
        "mode": .string("private"), "member_count": .integer(0),
      ])
      for key in header.normalization.timelinePath.reversed() { list = .object([key: list]) }
      pages.insert(list, at: 0)
    }
    await transport.replace(pages)
    let ticket = try await store.begin(.refresh, binding: binding)
    let delivery = try await source.fetch(ticket)
    try await source.validate(delivery.lease)
    try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
    return try await TimelineProjector().project(store.snapshot(binding))
  }
}

actor AppearanceTransport: HTTPTransport {
  private var pages: [JSONValue] = []
  func replace(_ pages: [JSONValue]) { self.pages = pages }
  /// A list's header and its posts are requested together; each takes its own page.
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    let header = request.url?.lastPathComponent == "ListByRestId"
    let index = pages.firstIndex { ($0.at(["list", "id_str"]) != nil) == header } ?? 0
    let page = pages.remove(at: index)
    return NetworkResponse(
      url: try #require(request.url), status: 200,
      body: try JSONEncoder().encode(JSONValue.object(["data": page])))
  }
}
