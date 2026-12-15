import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostTestSupport
import Testing
import UniformTypeIdentifiers

@testable import RoostUI

private actor TrackingPrefetchLoader: ImageLoading {
  enum Event: Sendable, Equatable {
    case started(TimelineImagePrefetchKey, NetworkPriority)
    case cancelled(TimelineImagePrefetchKey)
  }

  nonisolated let events = TestEvents<Event>()
  private var pending:
    [UUID: (
      key: TimelineImagePrefetchKey, continuation: CheckedContinuation<LoadedImage, any Error>
    )] = [:]
  private(set) var startedRequests: [ImageRequest] = []
  private(set) var cancelledKeys: [TimelineImagePrefetchKey] = []

  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }

  func load(_ request: ImageRequest) async throws -> LoadedImage {
    let key = TimelineImagePrefetchKey(request)
    let id = UUID()
    startedRequests.append(request)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        pending[id] = (key, continuation)
        events.send(.started(key, request.priority))
      }
    } onCancel: {
      Task { await self.cancel(id: id) }
    }
  }

  private func cancel(id: UUID) {
    guard let entry = pending.removeValue(forKey: id) else { return }
    cancelledKeys.append(entry.key)
    events.send(.cancelled(entry.key))
    entry.continuation.resume(throwing: CancellationError())
  }

  func finishAll() {
    let items = Array(pending.values)
    pending.removeAll()
    for item in items {
      item.continuation.resume(throwing: CancellationError())
    }
  }

  func pendingCount(for key: TimelineImagePrefetchKey) -> Int {
    pending.values.filter { $0.key == key }.count
  }
}

private actor PrefetchMockCache: MediaByteCaching {
  private(set) var storedKeys: [MediaByteKey] = []
  func load(_ key: MediaByteKey, owner: AccountRef?) async throws -> MediaCachedBytes? { nil }
  func store(_ data: Data, for key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?)
    async throws -> MediaCachedBytes
  {
    storedKeys.append(key)
    return MediaCachedBytes(data: data, expiresAt: Date().addingTimeInterval(maxAge ?? 3600))
  }
  func remove(_ key: MediaByteKey, owner: AccountRef?) async throws {}
}

private actor GatedHTTPTransport: HTTPTransport {
  private let body: Data
  private var holdRequests: Bool
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private(set) var requestCount = 0
  private(set) var recordedPriorities: [NetworkPriority] = []

  init(body: Data, holdRequests: Bool = false) {
    self.body = body
    self.holdRequests = holdRequests
  }

  func releaseAll() {
    holdRequests = false
    let current = waiters
    waiters.removeAll()
    for waiter in current { waiter.resume() }
  }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }

  func send(
    _ request: URLRequest, maximumBytes: Int, priority: NetworkPriority
  ) async throws -> NetworkResponse {
    requestCount += 1
    recordedPriorities.append(priority)
    if holdRequests {
      await withCheckedContinuation { continuation in
        waiters.append(continuation)
      }
    }
    try Task.checkCancellation()
    return NetworkResponse(
      url: request.url!, status: 200,
      headers: ["cache-control": "public, max-age=3600"], body: body)
  }
}

private struct AccountTestAuthorization: ImageAuthorizing {
  func validate(_ access: ImageAccess, credential: CredentialRef?) async throws {}
  func request(url: URL, access: ImageAccess) async throws -> AuthorizedImageRequest {
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    let credential: CredentialRef?
    if case .account(let owner) = access {
      credential = CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1)
    } else {
      credential = nil
    }
    return AuthorizedImageRequest(request: req, credential: credential)
  }
}

private func makeTinyPNGData() throws -> Data {
  let context = try #require(
    unsafe CGContext(
      data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
  let cgImage = try #require(context.makeImage())
  let data = NSMutableData()
  let destination = try #require(
    CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(destination, cgImage, nil)
  #expect(CGImageDestinationFinalize(destination))
  return data as Data
}

@MainActor struct TimelineImagePrefetchTests {
  private let accountA = AccountRef(id: AccountID(userID: "prefetch-a"), sessionGeneration: 1)
  private let accountB = AccountRef(id: AccountID(userID: "prefetch-b"), sessionGeneration: 1)
  private let environment = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)

  private func makeContext(
    width: CGFloat = 393,
    scale: CGFloat = 3,
    quality: ImageQualityPreference = .auto,
    accessibility: Bool = false,
    sensitive: SensitiveMediaSettings? = nil
  ) -> TimelineRowImageContext {
    TimelineRowImageContext(
      containerWidth: width,
      scale: scale,
      density: .comfortable,
      imageQuality: quality,
      environment: environment,
      isAccessibilitySize: accessibility,
      sensitiveSettings: sensitive)
  }

  private func makeRow(
    entryID: String,
    post: PostRowModel,
    query: QueryIdentity
  ) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entryID),
      pinned: false,
      children: [TimelineChildRow(id: "child-\(entryID)", content: .post(post))],
      occurrences: [])
  }

  @Test func plannedPrefetchRequestsMatchDisplayedRequestIdentitiesWithBackgroundPriority() throws {
    let query = QueryIdentity(account: accountA.id, timeline: .home)
    let context = makeContext(width: 393, scale: 3, quality: .explicit(.large))
    let avatarURL = try #require(URL(string: "https://pbs.twimg.com/profile_images/1/avatar.jpg"))
    let photoURL = try #require(URL(string: "https://pbs.twimg.com/media/post-photo.jpg"))
    let quoteAvatarURL = try #require(URL(string: "https://pbs.twimg.com/profile_images/2/qa.jpg"))
    let quoteMediaURL = try #require(URL(string: "https://pbs.twimg.com/media/quote-thumb.jpg"))
    let cardImageURL = try #require(URL(string: "https://pbs.twimg.com/card_img/1/card.jpg"))

    let author = UserRowModel(
      id: UserIdentity(userID: "author-1"), name: "Author", username: "author", avatar: avatarURL,
      bio: nil, followers: nil, following: nil, available: true)
    let postMedia = Media(
      id: .remote("m1"), kind: .image, previewURL: photoURL, alt: nil, width: 1200, height: 800,
      durationMilliseconds: nil, variants: [])
    let quoteMedia = Media(
      id: .remote("qm1"), kind: .image, previewURL: quoteMediaURL, alt: nil, width: 1600,
      height: 900, durationMilliseconds: nil, variants: [])
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "q1"), author: "Quoted", text: AttributedString("Quoted text"),
      available: true, username: "quoted", authorAvatar: quoteAvatarURL, media: [quoteMedia])
    let card = PostCard(
      kind: .summaryLargeImage, url: try #require(URL(string: "https://example.com/article")),
      title: "Card title", summary: "Card summary",
      image: PostCard.Image(url: cardImageURL, width: 800, height: 420, alt: nil))
    let post = PostRowModel(
      id: PostIdentity(postID: "p1"), owner: accountA, revision: 1, author: author,
      text: AttributedString("Post body"), createdAt: nil, counts: [:], media: [postMedia],
      quote: quote, repostedBy: nil, article: nil, available: true, card: card)
    let row = makeRow(entryID: "e1", post: post, query: query)

    let prefetched = TimelineImageRequestPlanner.requests(
      for: row, query: query, account: accountA, mediaGrid: false, context: context,
      priority: .prefetch)
    #expect(prefetched.count == 5)
    #expect(prefetched.allSatisfy { $0.priority == ImageRequest.backgroundPriority })

    let columnWidth = TimelinePostView.estimatedContentWidth(
      containerWidth: 393, hasAvatarColumn: true, density: .comfortable)
    let cardImage = try #require(card.image)
    let reqAvatar = try #require(
      TimelineImageRequestPlanner.avatarRequest(
        url: avatarURL, diameter: ReadingStyle.avatar, owner: accountA, environment: environment,
        scale: 3, priority: .interactive))
    let reqCard = try #require(
      TimelineImageRequestPlanner.cardImageRequest(
        image: cardImage, dimension: 72, owner: accountA, imageQuality: .explicit(.large),
        environment: environment, scale: 3, priority: .interactive))
    let reqMedia = try #require(
      TimelineImageRequestPlanner.postMediaRequest(
        media: postMedia, columnWidth: columnWidth, owner: accountA,
        imageQuality: .explicit(.large), environment: environment, scale: 3, priority: .interactive)
    )
    let reqQuoteAvatar = try #require(
      TimelineImageRequestPlanner.avatarRequest(
        url: quoteAvatarURL, diameter: TimelinePostView.quoteAvatar, owner: accountA,
        environment: environment, scale: 3, priority: .interactive))
    let reqQuoteMedia = try #require(
      TimelineImageRequestPlanner.quoteMediaRequest(
        media: quoteMedia, hasSideThumbnail: true, columnWidth: columnWidth, owner: accountA,
        imageQuality: .explicit(.large), environment: environment, scale: 3, priority: .interactive)
    )
    let expectedDisplayed = [reqAvatar, reqCard, reqMedia, reqQuoteAvatar, reqQuoteMedia]

    #expect(
      prefetched.map(TimelineImagePrefetchKey.init)
        == expectedDisplayed.map(TimelineImagePrefetchKey.init))
  }

  @Test func plannerSkipsMaskedSensitiveMediaAndCollapsedFilteredPosts() throws {
    let query = QueryIdentity(account: accountA.id, timeline: .home)
    let context = makeContext()
    let avatarURL = try #require(URL(string: "https://pbs.twimg.com/profile_images/1/a.jpg"))
    let sensitiveURL = try #require(URL(string: "https://pbs.twimg.com/media/sensitive.jpg"))
    let filteredURL = try #require(URL(string: "https://pbs.twimg.com/media/filtered.jpg"))

    let author = UserRowModel(
      id: UserIdentity(userID: "u1"), name: "User", username: "user", avatar: avatarURL,
      bio: nil, followers: nil, following: nil, available: true)
    let sensitiveMedia = Media(
      id: .remote("sm1"), kind: .image, previewURL: sensitiveURL, alt: nil, width: 800,
      height: 600, durationMilliseconds: nil, variants: [])
    let warnedPost = PostRowModel(
      id: PostIdentity(postID: "warned"), owner: accountA, revision: 1, author: author,
      text: AttributedString("Warned"), createdAt: nil, counts: [:], media: [sensitiveMedia],
      quote: nil, repostedBy: nil, article: nil, available: true,
      mediaWarning: PostMediaWarning(title: "Sensitive", text: "Warning"))

    // Masked sensitive media: only author avatar is prefetched, NEVER the warned media.
    let masked = TimelineImageRequestPlanner.requests(
      for: makeRow(entryID: "e-warn", post: warnedPost, query: query),
      query: query, account: accountA, mediaGrid: false, context: context)
    #expect(masked.count == 1)
    #expect(
      masked.first?.resource.identity != (try ImageVariantResolver.resolve(sensitiveURL)).identity)

    // Once revealed by the reader on this page, the media becomes eligible.
    let revealed = TimelineImageRequestPlanner.requests(
      for: makeRow(entryID: "e-warn", post: warnedPost, query: query),
      query: query, account: accountA, mediaGrid: false,
      isMediaWarningRevealed: { _, _ in true }, context: context)
    #expect(revealed.count == 2)

    // Filtered & collapsed post: ZERO requests (neither avatar nor media).
    let filteredMedia = Media(
      id: .remote("fm1"), kind: .image, previewURL: filteredURL, alt: nil, width: 800,
      height: 600, durationMilliseconds: nil, variants: [])
    let filteredPost = PostRowModel(
      id: PostIdentity(postID: "filtered"), owner: accountA, revision: 1, author: author,
      text: AttributedString("Filtered"), createdAt: nil, counts: [:], media: [filteredMedia],
      quote: nil, repostedBy: nil, article: nil, available: true,
      filtered: FilterNotice(rule: "r1", source: "local", summary: "Muted keyword"))
    let collapsed = TimelineImageRequestPlanner.requests(
      for: makeRow(entryID: "e-filter", post: filteredPost, query: query),
      query: query, account: accountA, mediaGrid: false, revealedPosts: [], context: context)
    #expect(collapsed.isEmpty)

    // Revealed filtered post is prefetched normally.
    let shown = TimelineImageRequestPlanner.requests(
      for: makeRow(entryID: "e-filter", post: filteredPost, query: query),
      query: query, account: accountA, mediaGrid: false, revealedPosts: ["filtered"],
      context: context)
    #expect(shown.count == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func prefetcherCancelsByItemIdentityAcrossReordersSharesAvatarsAndCancelsOnAccountSwitch()
    async throws
  {
    let loader = TrackingPrefetchLoader()
    let prefetcher = TimelineImagePrefetcher()
    defer {
      prefetcher.cancelAll()
      Task { await loader.finishAll() }
    }

    let queryA = QueryIdentity(account: accountA.id, timeline: .home)
    let item1 = TimelineListItemID.row(.entry(EntryIdentity(query: queryA, entryID: "row-1")))
    let item2 = TimelineListItemID.row(.entry(EntryIdentity(query: queryA, entryID: "row-2")))

    let sharedAvatar = try #require(
      TimelineImageRequestPlanner.avatarRequest(
        url: URL(string: "https://pbs.twimg.com/profile_images/1/shared.jpg"),
        owner: accountA, environment: environment, scale: 3, priority: .prefetch))
    let photo1 = try #require(
      TimelineImageRequestPlanner.postMediaRequest(
        media: Media(
          id: .remote("p1"), kind: .image,
          previewURL: URL(string: "https://pbs.twimg.com/media/p1.jpg"), alt: nil, width: 800,
          height: 600, durationMilliseconds: nil, variants: []),
        columnWidth: 300, owner: accountA, imageQuality: .auto, environment: environment, scale: 3,
        priority: .prefetch))
    let photo2 = try #require(
      TimelineImageRequestPlanner.postMediaRequest(
        media: Media(
          id: .remote("p2"), kind: .image,
          previewURL: URL(string: "https://pbs.twimg.com/media/p2.jpg"), alt: nil, width: 800,
          height: 600, durationMilliseconds: nil, variants: []),
        columnWidth: 300, owner: accountA, imageQuality: .auto, environment: environment, scale: 3,
        priority: .prefetch))

    let avatarKey = TimelineImagePrefetchKey(sharedAvatar)
    let photo1Key = TimelineImagePrefetchKey(photo1)
    let photo2Key = TimelineImagePrefetchKey(photo2)

    prefetcher.prefetch(
      items: [
        (itemID: item1, requests: [sharedAvatar, photo1]),
        (itemID: item2, requests: [sharedAvatar, photo2]),
      ],
      account: accountA, loader: loader)

    // Wait for all 3 distinct loads to start (shared avatar coalesced across item1 & item2).
    var started: Set<TimelineImagePrefetchKey> = []
    while started.count < 3 {
      if case .started(let key, let priority) = try await loader.events.next() {
        #expect(priority == ImageRequest.backgroundPriority)
        started.insert(key)
      }
    }
    #expect(await loader.startedRequests.count == 3)

    // Cancelling item1 cancels photo1 ONLY; sharedAvatar stays alive because item2 still holds it,
    // and photo2 stays alive regardless of index order.
    prefetcher.cancel(items: [item1])
    _ = try await loader.events.next(where: { $0 == .cancelled(photo1Key) })
    #expect(await loader.pendingCount(for: photo1Key) == 0)
    #expect(await loader.pendingCount(for: avatarKey) == 1)
    #expect(await loader.pendingCount(for: photo2Key) == 1)

    // Switching account cancels ALL remaining old-account prefetch tasks immediately.
    let queryB = QueryIdentity(account: accountB.id, timeline: .home)
    let itemB = TimelineListItemID.row(.entry(EntryIdentity(query: queryB, entryID: "row-b")))
    prefetcher.reconcile(validItems: [itemB], account: accountB, loader: loader)
    var cancelledAfterSwitch: Set<TimelineImagePrefetchKey> = []
    while cancelledAfterSwitch.count < 2 {
      if case .cancelled(let key) = try await loader.events.next() {
        cancelledAfterSwitch.insert(key)
      }
    }
    #expect(cancelledAfterSwitch == [avatarKey, photo2Key])
    #expect(prefetcher.activeTaskCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func cancellingPrefetchDoesNotInterruptVisibleConsumerAndCompletedPrefetchHitsMemoryCache()
    async throws
  {
    let png = try makeTinyPNGData()
    let transport = GatedHTTPTransport(body: png, holdRequests: true)
    let cache = PrefetchMockCache()
    let loader = try ImageLoader(
      transport: transport, cache: cache, authorization: AccountTestAuthorization())
    let prefetcher = TimelineImagePrefetcher()

    let query = QueryIdentity(account: accountA.id, timeline: .home)
    let itemID = TimelineListItemID.row(.entry(EntryIdentity(query: query, entryID: "shared-row")))
    let media = Media(
      id: .remote("shared-img"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/shared-img.jpg"), alt: nil, width: 64,
      height: 64, durationMilliseconds: nil, variants: [])

    let prefetchReq = try #require(
      TimelineImageRequestPlanner.postMediaRequest(
        media: media, columnWidth: 300, owner: accountA, imageQuality: .auto,
        environment: environment, scale: 2, priority: .prefetch))
    let visibleReq = try #require(
      TimelineImageRequestPlanner.postMediaRequest(
        media: media, columnWidth: 300, owner: accountA, imageQuality: .auto,
        environment: environment, scale: 2, priority: .interactive))

    // 1. Start prefetch (background priority) while transport holds the transfer.
    prefetcher.prefetch(
      items: [(itemID: itemID, requests: [prefetchReq])], account: accountA, loader: loader)
    while await transport.requestCount == 0 {
      await Task.yield()
    }

    // 2. Visible row joins the same transfer at interactive priority.
    let visibleTask = Task { try await loader.load(visibleReq) }
    try await Task.sleep(for: .milliseconds(20))

    // 3. Cancel the prefetch task; the visible row's consumer must survive and finish cleanly.
    prefetcher.cancel(items: [itemID])
    await transport.releaseAll()
    let loaded = try await visibleTask.value
    #expect(loaded.source == .network)
    #expect(await transport.requestCount == 1)

    // 4. Subsequent preview() for the displayed request hits the memory cache with ZERO new HTTP fetches.
    let cached = try await loader.preview(visibleReq)
    #expect(cached?.source == .memory)
    #expect(await transport.requestCount == 1)
  }
}
