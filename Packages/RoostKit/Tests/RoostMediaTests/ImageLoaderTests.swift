import CoreGraphics
import Foundation
import ImageIO
import RoostIdentity
import RoostNetworking
import Testing
import UniformTypeIdentifiers

@testable import RoostMedia

private enum ImageFixtureError: Error { case encoding, disk }
private func imageFixture(width: Int = 400, height: Int = 200, orientation: Int = 1) throws -> Data
{
  let context = try #require(
    unsafe CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  )
  context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
  context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  let image = try #require(context.makeImage())
  let data = NSMutableData()
  let destination = try #require(
    CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(
    destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
  guard CGImageDestinationFinalize(destination) else { throw ImageFixtureError.encoding }
  return data as Data
}
private actor FixtureByteCache: MediaByteCaching {
  var values: [MediaByteKey: Data] = [:]
  var writes = 0
  var loads = 0
  var removals = 0
  var failsWrites = false
  var expirations: [MediaByteKey: Date] = [:]
  func load(_ key: MediaByteKey, owner: AccountRef? = nil) -> MediaCachedBytes? {
    loads += 1
    return values[key].map {
      MediaCachedBytes(data: $0, expiresAt: expirations[key] ?? .distantFuture)
    }
  }
  @discardableResult
  func store(
    _ data: Data, for key: MediaByteKey, owner: AccountRef? = nil, maxAge: TimeInterval? = nil
  ) throws -> MediaCachedBytes {
    if failsWrites { throw ImageFixtureError.disk }
    values[key] = data
    let expiresAt = maxAge.map { Date().addingTimeInterval($0) } ?? .distantFuture
    expirations[key] = expiresAt
    writes += 1
    return MediaCachedBytes(data: data, expiresAt: expiresAt)
  }
  func remove(_ key: MediaByteKey, owner: AccountRef? = nil) {
    removals += 1
    values.removeValue(forKey: key)
    expirations.removeValue(forKey: key)
  }
  func failWrites() { failsWrites = true }
}
private actor PausedImageByteCache: MediaByteCaching {
  private var waiting: CheckedContinuation<Void, any Error>?
  private let starts = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private(set) var writes = 0
  func started() -> AsyncStream<Void> { starts.stream }
  func load(_ key: MediaByteKey, owner: AccountRef?) -> MediaCachedBytes? { nil }
  func store(_ data: Data, for key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?)
    async throws -> MediaCachedBytes
  {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        waiting = continuation
        starts.continuation.yield(())
      }
      try Task.checkCancellation()
      writes += 1
      return MediaCachedBytes(data: data, expiresAt: .distantFuture)
    } onCancel: {
      Task { await self.cancel() }
    }
  }
  func remove(_ key: MediaByteKey, owner: AccountRef?) {}
  func finish() {
    waiting?.resume()
    waiting = nil
  }
  private func cancel() {
    waiting?.resume(throwing: CancellationError())
    waiting = nil
  }
}
private actor PausedLoadByteCache: MediaByteCaching {
  struct LoadEvent: Sendable {
    let id: Int
    let key: MediaByteKey
    let owner: AccountRef?
  }
  private struct PendingLoad {
    let snapshot: MediaCachedBytes?
    let continuation: CheckedContinuation<MediaCachedBytes?, any Error>
  }
  var values: [MediaByteKey: Data] = [:]
  var expirations: [MediaByteKey: Date] = [:]
  private(set) var loads = 0
  private(set) var cancelledLoads = 0
  private(set) var writes = 0
  private(set) var removals = 0
  private var pauseLoads: Bool
  private var pauseStores: Bool
  private var pauseRemovals: Bool
  private var pendingLoads: [Int: PendingLoad] = [:]
  private var pendingStore: CheckedContinuation<Void, any Error>?
  private var pendingRemoval: CheckedContinuation<Void, Never>?
  private let loadEventsPair = AsyncStream<LoadEvent>.makeStream(bufferingPolicy: .unbounded)
  private let cancelledLoadsPair = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private let storeEventsPair = AsyncStream<Void>.makeStream(bufferingPolicy: .unbounded)
  private let removalEventsPair = AsyncStream<Void>.makeStream(bufferingPolicy: .unbounded)

  init(pauseLoads: Bool = true, pauseStores: Bool = false, pauseRemovals: Bool = false) {
    self.pauseLoads = pauseLoads
    self.pauseStores = pauseStores
    self.pauseRemovals = pauseRemovals
  }
  func loadEvents() -> AsyncStream<LoadEvent> { loadEventsPair.stream }
  func cancelledLoadEvents() -> AsyncStream<Int> { cancelledLoadsPair.stream }
  func storeEvents() -> AsyncStream<Void> { storeEventsPair.stream }
  func removalEvents() -> AsyncStream<Void> { removalEventsPair.stream }
  func setPauseLoads(_ paused: Bool) { pauseLoads = paused }
  func setPauseStores(_ paused: Bool) { pauseStores = paused }

  func load(_ key: MediaByteKey, owner: AccountRef? = nil) async throws -> MediaCachedBytes? {
    loads += 1
    let id = loads
    let snapshot = values[key].map {
      MediaCachedBytes(data: $0, expiresAt: expirations[key] ?? .distantFuture)
    }
    let event = LoadEvent(id: id, key: key, owner: owner)
    guard pauseLoads else {
      loadEventsPair.continuation.yield(event)
      return snapshot
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          cancelledLoads += 1
          cancelledLoadsPair.continuation.yield(cancelledLoads)
          loadEventsPair.continuation.yield(event)
          continuation.resume(throwing: CancellationError())
          return
        }
        pendingLoads[id] = PendingLoad(snapshot: snapshot, continuation: continuation)
        loadEventsPair.continuation.yield(event)
      }
    } onCancel: {
      Task { await self.cancelLoad(id) }
    }
  }
  func releaseLoad(_ id: Int) {
    guard let pending = pendingLoads.removeValue(forKey: id) else { return }
    pending.continuation.resume(returning: pending.snapshot)
  }
  func releaseAllLoads() {
    let entries = pendingLoads
    pendingLoads.removeAll()
    for pending in entries.values { pending.continuation.resume(returning: pending.snapshot) }
  }
  private func cancelLoad(_ id: Int) {
    guard let pending = pendingLoads.removeValue(forKey: id) else { return }
    cancelledLoads += 1
    cancelledLoadsPair.continuation.yield(cancelledLoads)
    pending.continuation.resume(throwing: CancellationError())
  }
  @discardableResult
  func store(
    _ data: Data, for key: MediaByteKey, owner: AccountRef? = nil, maxAge: TimeInterval? = nil
  ) async throws -> MediaCachedBytes {
    if pauseStores {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
          }
          pendingStore = continuation
          storeEventsPair.continuation.yield(())
        }
        try Task.checkCancellation()
      } onCancel: {
        Task { await self.cancelStore() }
      }
    }
    values[key] = data
    let expiresAt = maxAge.map { Date().addingTimeInterval($0) } ?? .distantFuture
    expirations[key] = expiresAt
    writes += 1
    return MediaCachedBytes(data: data, expiresAt: expiresAt)
  }
  func releaseStore() {
    pendingStore?.resume()
    pendingStore = nil
  }
  private func cancelStore() {
    pendingStore?.resume(throwing: CancellationError())
    pendingStore = nil
  }
  func remove(_ key: MediaByteKey, owner: AccountRef? = nil) async {
    if pauseRemovals {
      await withCheckedContinuation { continuation in
        pendingRemoval = continuation
        removalEventsPair.continuation.yield(())
      }
    }
    removals += 1
    values.removeValue(forKey: key)
    expirations.removeValue(forKey: key)
  }
  func releaseRemoval() {
    pendingRemoval?.resume()
    pendingRemoval = nil
  }
}

private actor FixtureImageTransport: HTTPTransport {
  var requests: [URLRequest] = []
  var priorities: [NetworkPriority] = []
  let response: @Sendable (URLRequest) throws -> NetworkResponse
  let suspended: Bool
  private var pending: [UUID: CheckedContinuation<NetworkResponse, any Error>] = [:]
  private let startedPair = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
  func started() -> AsyncStream<Int> { startedPair.stream }
  init(
    suspended: Bool = false, response: @escaping @Sendable (URLRequest) throws -> NetworkResponse
  ) {
    self.suspended = suspended
    self.response = response
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }
  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    requests.append(request)
    priorities.append(priority)
    startedPair.continuation.yield(requests.count)
    if !suspended { return try response(request) }
    let id = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { pending[id] = $0 }
    } onCancel: {
      Task { await self.cancel(id) }
    }
  }
  func release() throws {
    let result = try response(#require(requests.first))
    let waiters = pending.values
    pending.removeAll()
    for continuation in waiters { continuation.resume(returning: result) }
  }
  private func cancel(_ id: UUID) {
    pending.removeValue(forKey: id)?.resume(throwing: CancellationError())
  }
}
private actor SequenceImageTransport: HTTPTransport {
  private var responses: [NetworkResponse]
  private(set) var requests = 0
  init(_ responses: [NetworkResponse]) { self.responses = responses }
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    requests += 1
    guard !responses.isEmpty else { throw ImageFixtureError.encoding }
    return responses.removeFirst()
  }
}
private actor KeyedPausedImageTransport: HTTPTransport {
  struct Started: Sendable {
    let id: Int
    let url: URL
    let cookie: String?
  }
  private struct Pending {
    let url: URL
    let continuation: CheckedContinuation<NetworkResponse, any Error>
  }
  private(set) var requests = 0
  private var pending: [Int: Pending] = [:]
  private let events = AsyncStream<Started>.makeStream(bufferingPolicy: .unbounded)
  func started() -> AsyncStream<Started> { events.stream }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }
  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    let url = try #require(request.url)
    requests += 1
    let id = requests
    let cookie = request.value(forHTTPHeaderField: "Cookie")
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        pending[id] = Pending(url: url, continuation: continuation)
        events.continuation.yield(Started(id: id, url: url, cookie: cookie))
      }
    } onCancel: {
      Task { await self.cancel(id) }
    }
  }
  func release(_ id: Int, body: Data, headers: [String: String] = ["Cache-Control": "max-age=60"]) {
    guard let entry = pending.removeValue(forKey: id) else { return }
    entry.continuation.resume(
      returning: NetworkResponse(url: entry.url, status: 200, headers: headers, body: body))
  }
  private func cancel(_ id: Int) {
    pending.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
  }
}

private actor PausedImageDecoder: ImageDecoding {
  private(set) var calls = 0
  private let readyPair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private var release: CheckedContinuation<Void, Never>?
  func ready() -> AsyncStream<Void> { readyPair.stream }
  func decode(_ data: Data, maximumDimension: Int, limits: ImageLimits) async throws -> DecodedImage
  {
    calls += 1
    let decoded = try await ImageIODecoder().decode(
      data, maximumDimension: maximumDimension, limits: limits)
    await withCheckedContinuation { continuation in
      release = continuation
      readyPair.continuation.yield(())
    }
    // Simulates a native decoder that has completed work while its consumer disappeared.
    return decoded
  }
  func finish() {
    release?.resume()
    release = nil
  }
}
private actor KeyedPausedImageDecoder: ImageDecoding {
  struct Started: Sendable {
    let call: Int
    let marker: UInt8
    let dimension: Int
    let startIndex: Int
    let byteCount: Int
    let bufferAddress: UInt
  }
  private(set) var calls = 0
  private let pausedDimension: Int?
  private var pending: [Int: (data: Data, continuation: CheckedContinuation<Void, Never>)] = [:]
  private let events = AsyncStream<Started>.makeStream(bufferingPolicy: .unbounded)
  init(pausedDimension: Int? = nil) { self.pausedDimension = pausedDimension }
  func started() -> AsyncStream<Started> { events.stream }
  func decode(_ data: Data, maximumDimension: Int, limits: ImageLimits) async throws -> DecodedImage
  {
    calls += 1
    let id = calls
    let marker = data.first ?? 1
    let bufferAddress = unsafe data.withUnsafeBytes { bytes in
      UInt(bitPattern: bytes.baseAddress)
    }
    let event = Started(
      call: id, marker: marker, dimension: maximumDimension, startIndex: data.startIndex,
      byteCount: data.count, bufferAddress: bufferAddress)
    if pausedDimension == nil || pausedDimension == maximumDimension {
      await withCheckedContinuation { continuation in
        pending[id] = (data, continuation)
        events.continuation.yield(event)
      }
    } else {
      events.continuation.yield(event)
    }
    let bitmap = try #require(
      unsafe CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    guard marker != 0 else { throw ImageFixtureError.encoding }
    let extent = Int(marker) * 100
    return try DecodedImage(
      image: #require(bitmap.makeImage()), sourceWidth: extent, sourceHeight: extent,
      requestedMaximumDimension: maximumDimension)
  }
  func finish(_ id: Int) { pending.removeValue(forKey: id)?.continuation.resume() }
}
private actor MultiAccountImageAuthorization: ImageAuthorizing {
  private let revisions: [AccountID: UInt64]
  init(_ accounts: [AccountRef]) {
    revisions = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, 1) })
  }
  func validate(_ access: ImageAccess, credential: CredentialRef?) throws {
    try Task.checkCancellation()
    guard case .account(let owner) = access, let revision = revisions[owner.id],
      credential == nil || (credential?.account == owner && credential?.revision == revision)
    else { throw OwnershipError.superseded }
  }
  func request(url: URL, access: ImageAccess) throws -> AuthorizedImageRequest {
    try validate(access, credential: nil)
    guard case .account(let owner) = access, let revision = revisions[owner.id] else {
      throw ImageLoadError.authenticationRequired
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("fixture=synthetic-\(owner.id.userID)", forHTTPHeaderField: "Cookie")
    return AuthorizedImageRequest(
      request: request,
      credential: CredentialRef(
        account: owner, audience: .xWeb, mode: .cookie, revision: revision))
  }
}
private actor MultiSessionImageAuthorization: ImageAuthorizing {
  private let allowed: Set<AccountRef>
  init(_ accounts: [AccountRef]) { allowed = Set(accounts) }
  func validate(_ access: ImageAccess, credential: CredentialRef?) throws {
    try Task.checkCancellation()
    guard case .account(let owner) = access, allowed.contains(owner),
      credential == nil || (credential?.account == owner && credential?.revision == 1)
    else { throw OwnershipError.superseded }
  }
  func request(url: URL, access: ImageAccess) throws -> AuthorizedImageRequest {
    try validate(access, credential: nil)
    guard case .account(let owner) = access else {
      throw ImageLoadError.authenticationRequired
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue(
      "fixture=synthetic-\(owner.id.userID)-\(owner.sessionGeneration)",
      forHTTPHeaderField: "Cookie")
    return AuthorizedImageRequest(
      request: request,
      credential: CredentialRef(
        account: owner, audience: .xWeb, mode: .cookie, revision: 1))
  }
}
private actor FixtureImageAuthorization: ImageAuthorizing {
  private var current: AccountRef
  private var revision: UInt64 = 1
  private var headers: [String: String]
  private let headerPath: String?
  private var failsRequests = false
  init(_ owner: AccountRef, headers: [String: String] = [:], headerPath: String? = nil) {
    current = owner
    self.headers = headers
    self.headerPath = headerPath
  }
  func setHeaders(_ headers: [String: String]) { self.headers = headers }
  func failRequests() { failsRequests = true }
  func rotate() { revision += 1 }
  func validate(_ access: ImageAccess, credential: CredentialRef?) throws {
    try Task.checkCancellation()
    guard access == .account(current), credential == nil || credential?.revision == revision else {
      throw OwnershipError.superseded
    }
  }
  func request(url: URL, access: ImageAccess) throws -> AuthorizedImageRequest {
    if failsRequests { throw ImageLoadError.authenticationRequired }
    try validate(access, credential: nil)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("fixture=synthetic", forHTTPHeaderField: "Cookie")
    if headerPath == nil || url.path == headerPath {
      for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    }
    return AuthorizedImageRequest(
      request: request,
      credential: CredentialRef(
        account: current, audience: .xWeb, mode: .cookie, revision: revision))
  }
}

struct ImageLoaderTests {
  /// A slow decoder may finish after an independent reload of the same URL. The older result
  /// still belongs to its caller but must not replace or remove the newer cache entry.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: ["network", "disk", "no-store"], [false, true])
  func laterResponseWinsEvenWhenItsDecodeFinishesFirst(
    earlier: String, laterNoStore: Bool
  ) async throws {
    let reload = try request(policy: .reload, dimension: 400)
    let cached = try request(policy: .cacheOnly, dimension: 400)
    let candidate = try #require(reload.resource.candidate(for: .small))
    let key = ImageLoader.key(reload, candidate)
    let cache = FixtureByteCache()
    func response(_ marker: UInt8, noStore: Bool) -> NetworkResponse {
      NetworkResponse(
        url: candidate.url, status: 200,
        headers: ["Cache-Control": noStore ? "no-store" : "max-age=60"],
        body: Data([marker, 2, 3, 4]))
    }
    let old = response(1, noStore: earlier == "no-store")
    let fresh = response(2, noStore: laterNoStore)
    if earlier == "disk" { try await cache.store(old.body, for: key) }
    let wire = SequenceImageTransport(earlier == "disk" ? [fresh] : [old, fresh])
    let decoder = KeyedPausedImageDecoder()
    let loader = try ImageLoader(transport: wire, cache: cache, decoder: decoder)
    var events = await decoder.started().makeAsyncIterator()
    let first = Task { try await loader.load(earlier == "disk" ? cached : reload) }
    let one = try #require(await events.next())
    let second = Task { try await loader.load(reload) }
    let two = try #require(await events.next())
    #expect(one.marker == 1 && two.marker == 2)
    await decoder.finish(two.call)
    #expect(try await second.value.decoded.sourceWidth == 200)
    await loader.waitForCacheWrites()
    await decoder.finish(one.call)
    #expect(try await first.value.decoded.sourceWidth == 100)
    await loader.waitForCacheWrites()
    #expect(await cache.values[key] == (laterNoStore ? nil : fresh.body))
    #expect(try await loader.preview(cached)?.decoded.sourceWidth == (laterNoStore ? nil : 200))
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func failedOrCancelledReloadLeavesEarlierSuccessfulResponseCacheable(cancel: Bool) async throws {
    let reload = try request(policy: .reload)
    let candidate = try #require(reload.resource.candidate(for: .small))
    let key = ImageLoader.key(reload, candidate)
    let cache = FixtureByteCache()
    let decoder = KeyedPausedImageDecoder()
    let wire = SequenceImageTransport([
      NetworkResponse(url: candidate.url, status: 200, body: Data([1])),
      NetworkResponse(url: candidate.url, status: 200, body: Data([cancel ? 2 : 0])),
    ])
    let loader = try ImageLoader(transport: wire, cache: cache, decoder: decoder)
    var events = await decoder.started().makeAsyncIterator()
    let first = Task { try await loader.load(reload) }
    let one = try #require(await events.next())
    let second = Task { try await loader.load(reload) }
    let two = try #require(await events.next())
    if cancel { second.cancel() }
    await decoder.finish(two.call)
    if cancel {
      await #expect(throws: CancellationError.self) { try await second.value }
    } else {
      await #expect(throws: ImageFixtureError.self) { try await second.value }
    }
    await decoder.finish(one.call)
    let valid = try await first.value
    await loader.waitForCacheWrites()
    #expect(valid.cacheWrite?.state == .saved)
    #expect(await cache.writes == 1)
    #expect(await cache.values[key] == Data([1]))
  }

  @Test func aFullPendingWriteBudgetKeepsTheDecodedImageWithoutQueuingMoreBytes() async throws {
    let cache = FixtureByteCache()
    let loader = try ImageLoader(
      transport: transport(try imageFixture()), cache: cache,
      limits: ImageLimits(maximumPendingCacheBytes: 1))
    let image = try await loader.load(request())
    #expect(image.source == .network && image.decoded.image.width > 0)
    #expect(image.cacheWrite?.state == .skipped && !image.cacheWriteFailed)
    await loader.waitForCacheWrites()
    #expect(await cache.writes == 0)
  }
  @Test(.timeLimit(.minutes(1)))
  func decodedNetworkImagesReturnBeforePersistenceAndReceiptsSettleAfterward() async throws {
    let cache = PausedImageByteCache()
    var starts = await cache.started().makeAsyncIterator()
    let loader = try ImageLoader(transport: transport(try imageFixture()), cache: cache)
    let result = try await loader.load(request())
    #expect(result.source == .network && result.cacheWritePending && !result.cacheWriteFailed)
    _ = try #require(await starts.next())
    #expect(await cache.writes == 0)
    await cache.finish()
    await loader.waitForCacheWrites()
    #expect(result.cacheWrite?.state == .saved && !result.cacheWritePending)
    #expect(await cache.writes == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func aSecondReadReusesFreshDecodedBytesWhileTheirDiskWriteIsHeld() async throws {
    let cache = PausedImageByteCache()
    var starts = await cache.started().makeAsyncIterator()
    let wire = transport(
      try imageFixture(), headers: ["Cache-Control": "max-age=60", "Vary": "origin"])
    let loader = try ImageLoader(transport: wire, cache: cache)
    let first = try await loader.load(request())
    try #require(first.cacheWritePending)
    _ = try #require(await starts.next())
    let second = try await loader.load(request())
    #expect(second.source == .memory && second.cacheWritePending && !second.isStale)
    #expect(first.cacheWrite === second.cacheWrite)
    #expect(await wire.requests.count == 1)
    #expect(await cache.writes == 0)
    await cache.finish()
    await loader.waitForCacheWrites()
    #expect(first.cacheWrite?.state == .saved && second.cacheWrite?.state == .saved)
  }

  @Test(.timeLimit(.minutes(1)))
  func aNoStoreReloadRetiresThePreviousPendingRepresentation() async throws {
    let bytes = try imageFixture()
    let value = try request()
    let url = try #require(value.resource.candidate(for: .small)?.url)
    let cache = PausedImageByteCache()
    var starts = await cache.started().makeAsyncIterator()
    let wire = SequenceImageTransport([
      NetworkResponse(url: url, status: 200, headers: ["Cache-Control": "max-age=60"], body: bytes),
      NetworkResponse(url: url, status: 200, headers: ["Cache-Control": "no-store"], body: bytes),
    ])
    let loader = try ImageLoader(transport: wire, cache: cache)
    let old = try await loader.load(value)
    _ = try #require(await starts.next())
    let next = try await loader.load(request(policy: .reload))
    #expect(next.source == .network && next.cacheWrite == nil)
    #expect(old.cacheWrite?.state == .cancelled)
    #expect(await cache.writes == 0)
    #expect(await wire.requests == 2)
    await #expect(throws: ImageLoadError.self) {
      try await loader.load(request(policy: .cacheOnly))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func clearingMemoryDrainsPendingWritesAndPreventsTheirLateRestoration() async throws {
    let cache = PausedImageByteCache()
    var starts = await cache.started().makeAsyncIterator()
    let wire = transport(try imageFixture())
    let loader = try ImageLoader(transport: wire, cache: cache)
    let first = try await loader.load(request())
    _ = try #require(await starts.next())
    await loader.clearMemory()
    #expect(first.cacheWrite?.state == .cancelled && !first.cacheWriteFailed)
    #expect(await cache.writes == 0)
    let next = try await loader.load(request())
    #expect(next.source == .network)
    _ = try #require(await starts.next())
    await cache.finish()
    await loader.waitForCacheWrites()
    let writes = await cache.writes
    #expect(next.cacheWrite?.state == .saved && writes == 1)
    #expect(await wire.requests.count == 2)
  }

  private let wifi = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
  private func request(
    quality: ImageQuality = .small, policy: ImageCachePolicy = .useCache,
    access: ImageAccess = .publicResource, dimension: Int = 100
  ) throws -> ImageRequest {
    ImageRequest(
      resource: try ImageVariantResolver.resolve(
        #require(URL(string: "https://pbs.twimg.com/media/fixture?format=jpg&name=small"))),
      access: access, preference: .explicit(quality), environment: wifi,
      maximumDimension: dimension, priority: .background, cachePolicy: policy)
  }
  private func avatarRequest(
    id: String = "1", policy: ImageCachePolicy = .useCache,
    access: ImageAccess = .publicResource, dimension: Int = 100
  ) throws -> ImageRequest {
    ImageRequest(
      resource: try ImageVariantResolver.resolve(
        #require(URL(string: "https://pbs.twimg.com/profile_images/\(id)/avatar.jpg"))),
      access: access, preference: .explicit(.small), environment: wifi,
      maximumDimension: dimension, priority: .background, cachePolicy: policy)
  }
  private func transport(_ data: Data, suspended: Bool = false, headers: [String: String] = [:])
    -> FixtureImageTransport
  {
    FixtureImageTransport(suspended: suspended) { request in
      NetworkResponse(url: try #require(request.url), status: 200, headers: headers, body: data)
    }
  }

  @Test func realImageIODownsamplingHonorsOrientationAndRejectsOversizedOrInvalidInput()
    async throws
  {
    let decoder = ImageIODecoder()
    let bytes = try imageFixture(orientation: 6)
    let image = try await decoder.decode(bytes, maximumDimension: 50, limits: ImageLimits())
    #expect(image.image.width == 25)
    #expect(image.image.height == 50)
    #expect(image.sourceWidth == 200)
    #expect(image.sourceHeight == 400)
    #expect(image.byteCost == image.image.bytesPerRow * 50)
    #expect(!image.isFullResolution)
    let rotated8 = try await decoder.decode(
      try imageFixture(orientation: 8), maximumDimension: 400, limits: ImageLimits())
    #expect(
      rotated8.sourceWidth == 200 && rotated8.sourceHeight == 400 && rotated8.isFullResolution)
    let upright = try await decoder.decode(
      try imageFixture(orientation: 1), maximumDimension: 400, limits: ImageLimits())
    #expect(
      upright.sourceWidth == 400 && upright.sourceHeight == 200 && upright.isFullResolution)
    await #expect(throws: ImageLoadError.self) {
      try await decoder.decode(
        bytes, maximumDimension: 100, limits: ImageLimits(maximumSourcePixels: 100))
    }
    await #expect(throws: ImageLoadError.self) {
      try await decoder.decode(
        Data("not an image".utf8), maximumDimension: 100, limits: ImageLimits())
    }
    await #expect(throws: ImageLoadError.self) {
      try await decoder.decode(bytes, maximumDimension: 0, limits: ImageLimits())
    }
  }

  @Test func test_MEDIA_04_higherQualityCachedBytesAvoidNetworkAndMissUsesPreference() async throws
  {
    let bytes = try imageFixture()
    let cache = FixtureByteCache()
    let wire = transport(bytes)
    let loader = try ImageLoader(transport: wire, cache: cache)
    let original = try request(quality: .original)
    let candidate = try #require(original.resource.candidate(for: .original))
    try await cache.store(bytes, for: ImageLoader.key(original, candidate))
    let small = try request()
    let first = try await loader.load(small)
    #expect(first.candidate.quality == .original)
    #expect(first.source == .disk)
    #expect(await wire.requests.isEmpty)
    let second = try await loader.load(small)
    #expect(second.source == .memory)
    #expect(await wire.requests.isEmpty)
    let emptyCache = FixtureByteCache()
    let missing = try ImageLoader(transport: wire, cache: emptyCache)
    let fetched = try await missing.load(small)
    #expect(fetched.source == .network)
    #expect(fetched.candidate.quality == .small)
    #expect(await wire.requests.first?.url?.absoluteString.hasSuffix("name=small") == true)
    #expect(await wire.priorities == [.background])
  }

  @Test func previewIsSeparateFromFinalImageAndCacheOnlyNeverFetches() async throws {
    let bytes = try imageFixture()
    let cache = FixtureByteCache()
    let wire = transport(bytes)
    let loader = try ImageLoader(transport: wire, cache: cache)
    let high = try request(quality: .original)
    let small = try #require(high.resource.candidate(for: .small))
    try await cache.store(bytes, for: ImageLoader.key(high, small))
    #expect(try await loader.preview(high)?.candidate.quality == .small)
    #expect(await wire.requests.isEmpty)
    #expect(try await loader.load(high).candidate.quality == .original)
    #expect(await wire.requests.count == 1)
    let other = try ImageLoader(transport: wire, cache: FixtureByteCache())
    await #expect(throws: ImageLoadError.self) { try await other.load(request(policy: .cacheOnly)) }
    #expect(await wire.requests.count == 1)
  }

  @Test func coalescedConsumersCancelIndependentlyAndNeverCacheACancelledFinalConsumer()
    async throws
  {
    let bytes = try imageFixture()
    let wire = transport(bytes, suspended: true)
    let cache = FixtureByteCache()
    let loader = try ImageLoader(transport: wire, cache: cache)
    let observations = await loader.transferObservations()
    let started = await wire.started()
    let value = try request(policy: .reload)
    let first = Task { try await loader.load(value) }
    let second = Task { try await loader.load(value) }
    for await statistics in observations where statistics.waiters == 2 { break }
    for await count in started where count == 1 { break }
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(await wire.requests.count == 1)
    try await wire.release()
    #expect(try await second.value.source == .network)
    let nextWire = transport(bytes, suspended: true)
    let nextCache = FixtureByteCache()
    let next = try ImageLoader(transport: nextWire, cache: nextCache)
    let nextEvents = await next.transferObservations()
    let abandoned = Task { try await next.load(value) }
    for await statistics in nextEvents where statistics.waiters == 1 { break }
    abandoned.cancel()
    await #expect(throws: CancellationError.self) { try await abandoned.value }
    #expect(await nextCache.writes == 0)
  }

  @Test func test_PLATFORM_05_cancelledConsumerRejectsLateDecodedImage() async throws {
    let decoder = PausedImageDecoder()
    let ready = await decoder.ready()
    let cache = FixtureByteCache()
    let loader = try ImageLoader(
      transport: transport(imageFixture()), cache: cache, decoder: decoder)
    let value = try request()
    let task = Task { try await loader.load(value) }
    for await _ in ready { break }
    task.cancel()
    await decoder.finish()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await cache.writes == 0)
    await #expect(throws: ImageLoadError.self) {
      try await loader.load(request(policy: .cacheOnly))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func networkConsumersShareDecodingAndOneCancellationDoesNotLoseTheOtherImage() async throws {
    let decoder = PausedImageDecoder()
    let wire = transport(try imageFixture(), suspended: true)
    let loader = try ImageLoader(transport: wire, cache: FixtureByteCache(), decoder: decoder)
    let transfers = await loader.transferObservations()
    let decodes = await loader.decodeObservations()
    let started = await wire.started()
    let ready = await decoder.ready()
    let value = try request(policy: .reload)
    let first = Task { try await loader.load(value) }
    let second = Task { try await loader.load(value) }
    for await state in transfers where state.waiters == 2 { break }
    for await count in started where count == 1 { break }
    try await wire.release()
    for await state in decodes where state.consumers == 2 { break }
    for await _ in ready { break }
    #expect(await decoder.calls == 1)
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    await decoder.finish()
    #expect(try await second.value.source == .network)
    await loader.waitForCacheWrites()
  }

  @Test(.timeLimit(.minutes(1)))
  func diskConsumersShareDecodingAndClearingTheirScopeRejectsLateResults() async throws {
    let bytes = try imageFixture()
    let value = try request(policy: .cacheOnly)
    let candidate = try #require(value.resource.candidate(for: .small))
    let cache = FixtureByteCache()
    try await cache.store(bytes, for: ImageLoader.key(value, candidate))
    let decoder = PausedImageDecoder()
    let loader = try ImageLoader(
      transport: transport(bytes), cache: cache, decoder: decoder,
      limits: ImageLimits(memoryBytes: 0))
    let decodes = await loader.decodeObservations()
    let ready = await decoder.ready()
    let first = Task { try await loader.load(value) }
    let second = Task { try await loader.load(value) }
    for await state in decodes where state.consumers == 2 { break }
    for await _ in ready { break }
    #expect(await decoder.calls == 1)
    await loader.clearMemory(scope: .publicResource)
    await #expect(throws: CancellationError.self) { try await first.value }
    await #expect(throws: CancellationError.self) { try await second.value }
    await decoder.finish()
    #expect(await cache.values[ImageLoader.key(value, candidate)] == bytes)
  }

  @Test func privateAccessRequiresAdapterAndRechecksCredentialAfterDecoding() async throws {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let wire = transport(try imageFixture())
    let cache = FixtureByteCache()
    let unauthenticated = try ImageLoader(transport: wire, cache: cache)
    await #expect(throws: ImageLoadError.self) {
      try await unauthenticated.load(request(access: .account(owner)))
    }
    #expect(await wire.requests.isEmpty)
    let auth = FixtureImageAuthorization(owner)
    let decoder = PausedImageDecoder()
    let ready = await decoder.ready()
    let loader = try ImageLoader(
      transport: wire, cache: cache, authorization: auth, decoder: decoder)
    let value = try request(access: .account(owner))
    let task = Task { try await loader.load(value) }
    for await _ in ready { break }
    await auth.rotate()
    await decoder.finish()
    await #expect(throws: OwnershipError.self) { try await task.value }
    #expect(await cache.writes == 0)
    #expect(
      ImageLoader.key(value, try #require(value.resource.candidate(for: .small))).namespace
        != "public")
  }

  @Test func noStoreResponsesAndCorruptCacheDoNotBecomePersistentSuccess() async throws {
    let bytes = try imageFixture()
    let cache = FixtureByteCache()
    let value = try request()
    let key = ImageLoader.key(value, try #require(value.resource.candidate(for: .small)))
    try await cache.store(Data("broken".utf8), for: key)
    let wire = transport(bytes, headers: ["Cache-Control": "no-store"])
    let loader = try ImageLoader(transport: wire, cache: cache)
    _ = try await loader.load(value)
    _ = try await loader.load(value)
    #expect(await wire.requests.count == 2)
    #expect(await cache.values.isEmpty)
    let failureCache = FixtureByteCache()
    await failureCache.failWrites()
    let transient = try ImageLoader(transport: transport(bytes), cache: failureCache)
    let decoded = try await transient.load(value)
    await transient.waitForCacheWrites()
    #expect(decoded.cacheWriteFailed && decoded.cacheWrite?.state == .failed)
  }
  @Test func aFailedDiskWriteStillLeavesTheDecodedImageInMemory() async throws {
    let cache = FixtureByteCache()
    await cache.failWrites()
    let wire = transport(try imageFixture())
    let loader = try ImageLoader(transport: wire, cache: cache)
    let first = try await loader.load(request())
    await loader.waitForCacheWrites()
    #expect(first.cacheWrite?.state == .failed)
    #expect(try await loader.load(request()).source == .memory)
    #expect(await wire.requests.count == 1)
  }

  @Test func aPreviewMissIsNotLookedUpOnDiskAgainAndMemoryIsSearchedFirst() async throws {
    let bytes = try imageFixture()
    let cache = FixtureByteCache()
    let wire = transport(bytes)
    let loader = try ImageLoader(transport: wire, cache: cache)
    let value = try request()
    let candidates = value.resource.candidates.count
    #expect(try await loader.preview(value) == nil)
    #expect(await cache.loads == candidates)
    #expect(try await loader.load(value, afterPreviewMiss: true).source == .network)
    #expect(await cache.loads == candidates)
    await loader.waitForCacheWrites()
    // An acceptable memory answer wins before higher-quality bytes are read from disk.
    let original = try #require(value.resource.candidate(for: .original))
    try await cache.store(bytes, for: ImageLoader.key(value, original))
    let loadsBefore = await cache.loads
    let hit = try await loader.load(value)
    #expect(hit.source == .memory && hit.candidate.quality == .small)
    #expect(await cache.loads == loadsBefore)
  }

  @Test func varyMetadataUsesABinaryFrameAndRejectsDamagedFrames() throws {
    let body = try imageFixture()
    let framed = ImageLoader.CachedBytes(data: body, varyFields: ["origin", "x-absent"])
    let encoded = try framed.encoded()
    #expect(encoded.count == ImageLoader.CachedBytes.prefix.count + 1 + 2 * 2 + 14 + body.count)
    #expect(try ImageLoader.CachedBytes.decode(encoded) == framed)
    #expect(try ImageLoader.CachedBytes(data: body, varyFields: []).encoded() == body)
    #expect(try ImageLoader.CachedBytes.decode(body).varyFields.isEmpty)
    for damaged in [
      ImageLoader.CachedBytes.prefix, ImageLoader.CachedBytes.prefix + Data([1, 0, 9, 0x61]),
      ImageLoader.CachedBytes.prefix + Data([0]),
    ] {
      #expect(throws: ImageLoadError.self) { try ImageLoader.CachedBytes.decode(damaged) }
    }
  }

  @Test func redirectsAreReauthorizedAndPrivateCrossOriginIsDeniedByDefault() async throws {

    let data = try imageFixture()
    let wire = FixtureImageTransport { request in
      let url = try #require(request.url)
      if url.host == "pbs.twimg.com" {
        return NetworkResponse(
          url: url, status: 302, headers: ["Location": "https://images.example.invalid/final.jpg"])
      }
      return NetworkResponse(url: url, status: 200, body: data)
    }
    let loader = try ImageLoader(transport: wire, cache: FixtureByteCache())
    _ = try await loader.load(request())
    #expect(await wire.requests.count == 2)
    #expect(await wire.requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let privateWire = FixtureImageTransport { request in
      NetworkResponse(
        url: try #require(request.url), status: 302,
        headers: ["Location": "https://unapproved.example.invalid/final.jpg"])
    }
    let authenticated = try ImageLoader(
      transport: privateWire, cache: FixtureByteCache(),
      authorization: FixtureImageAuthorization(owner))
    await #expect(throws: ImageLoadError.self) {
      try await authenticated.load(request(access: .account(owner)))
    }
    #expect(await privateWire.requests.count == 1)
  }

  @Test func staleBytesRemainAvailableForOfflinePreviewButNormalLoadFetchesAgain() async throws {
    let bytes = try imageFixture()
    let cache = FixtureByteCache()
    let value = try request()
    let key = ImageLoader.key(value, try #require(value.resource.candidate(for: .small)))
    try await cache.store(bytes, for: key, maxAge: 0)
    let wire = transport(bytes, headers: ["Cache-Control": "max-age=60"])
    let loader = try ImageLoader(transport: wire, cache: cache)
    #expect(try await loader.preview(value)?.isStale == true)
    #expect(try await loader.load(request(policy: .cacheOnly)).isStale)
    #expect(await wire.requests.isEmpty)
    #expect(try await loader.load(value).source == .network)
    #expect(await wire.requests.count == 1)
    #expect(try await loader.load(value).isStale == false)
    #expect(await wire.requests.count == 1)
  }

  @Test func revalidationAndPublicPrivateResponsesBypassReuse() async throws {
    let bytes = try imageFixture()
    for headers in [
      ["Cache-Control": "no-cache"], ["Cache-Control": "max-age=60, must-revalidate"],
      ["Cache-Control": "no-cache = Accept"], ["Cache-Control": "proxy-revalidate"],
      ["Cache-Control": "private = Cookie"],
    ] {
      let cache = FixtureByteCache()
      let wire = transport(bytes, headers: headers.merging(["Vary": "origin"]) { old, _ in old })
      let loader = try ImageLoader(transport: wire, cache: cache)
      _ = try await loader.load(request())
      _ = try await loader.load(request())
      await loader.waitForCacheWrites()
      #expect(await wire.requests.count == 2)
      #expect(await cache.values.isEmpty)
      #expect(try await loader.preview(request()) == nil)
      await #expect(throws: ImageLoadError.self) {
        try await loader.load(request(policy: .cacheOnly))
      }
    }
  }

  @Test(arguments: ["origin", "Accept", " \tOrIgIn , X-Absent\t, , oRiGiN "])
  func absentVaryFieldsAreReusedFromMemoryAndDisk(vary: String) async throws {
    let cache = FixtureByteCache()
    let wire = transport(
      try imageFixture(), headers: ["Cache-Control": "public, max-age=604800", "vArY": vary])
    let loader = try ImageLoader(transport: wire, cache: cache)
    let value = try request()
    let first = try await loader.load(value)
    await loader.waitForCacheWrites()
    #expect(first.source == .network && first.cacheWrite?.state == .saved)
    #expect(try await loader.load(value).source == .memory)
    let restarted = try ImageLoader(transport: wire, cache: cache)
    #expect(try await restarted.load(value).source == .disk)
    #expect(try await restarted.load(value).source == .memory)
    #expect(await wire.requests.count == 1)
    #expect(await wire.requests.first?.value(forHTTPHeaderField: "Origin") == nil)
    #expect(await cache.writes == 1)
  }

  @Test(
    arguments: ["origin", " \tOrIgIn , X-Absent ", "x-absent, CoOkIe"],
    ["https://example.invalid", ""])
  func presentVaryFieldsBypassReuse(vary: String, origin: String) async throws {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let auth = FixtureImageAuthorization(owner, headers: ["oRiGiN": origin])
    let cache = FixtureByteCache()
    let wire = transport(
      try imageFixture(), headers: ["Cache-Control": "max-age=60", "Vary": vary])
    let loader = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let value = try request(access: .account(owner))
    let first = try await loader.load(value)
    #expect(first.source == .network && first.cacheWrite == nil)
    #expect(try await loader.load(value).source == .network)
    await loader.waitForCacheWrites()
    #expect(await wire.requests.count == 2)
    #expect(await wire.requests.allSatisfy { $0.value(forHTTPHeaderField: "Origin") == origin })
    #expect(await cache.values.isEmpty)
    #expect(try await loader.preview(value) == nil)
    await #expect(throws: ImageLoadError.self) {
      try await loader.load(request(policy: .cacheOnly, access: .account(owner)))
    }
  }

  @Test(arguments: ["*", " origin , \t* \t, X-Absent"])
  func wildcardVaryBypassesReuse(vary: String) async throws {
    let cache = FixtureByteCache()
    let wire = transport(
      try imageFixture(), headers: ["Cache-Control": "max-age=60", "Vary": vary])
    let loader = try ImageLoader(transport: wire, cache: cache)
    _ = try await loader.load(request())
    _ = try await loader.load(request())
    await loader.waitForCacheWrites()
    #expect(await wire.requests.count == 2)
    #expect(await cache.values.isEmpty)
    #expect(try await loader.preview(request()) == nil)
  }

  @Test func cachedVaryDoesNotMatchWhenOutgoingHeaderNamesChange() async throws {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let auth = FixtureImageAuthorization(owner)
    let cache = FixtureByteCache()
    let wire = transport(
      try imageFixture(), headers: ["Cache-Control": "max-age=60", "Vary": "origin"])
    let loader = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let value = try request(access: .account(owner))
    let first = try await loader.load(value)
    await loader.waitForCacheWrites()
    try #require(first.cacheWrite?.state == .saved)
    #expect(try await loader.load(value).source == .memory)
    await auth.setHeaders(["Accept-Language": "en"])
    #expect(try await loader.load(value).source == .memory)
    await auth.setHeaders(["Origin": "https://example.invalid"])
    let restarted = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    for reader in [loader, restarted] {
      #expect(try await reader.preview(value) == nil)
      await #expect(throws: ImageLoadError.self) {
        try await reader.load(request(policy: .cacheOnly, access: .account(owner)))
      }
    }
    #expect(await wire.requests.count == 1)
    await auth.setHeaders([:])
    #expect(try await loader.load(value).source == .memory)
    #expect(try await restarted.load(value).source == .disk)
    await auth.setHeaders(["Origin": "https://example.invalid"])
    for reader in [loader, restarted] {
      let result = try await reader.load(value)
      #expect(result.source == .network && result.cacheWrite == nil)
    }
    #expect(await wire.requests.count == 3)
    #expect(await cache.values.isEmpty)
    await auth.setHeaders([:])
    #expect(try await loader.preview(value) == nil)
    #expect(try await restarted.preview(value) == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func pendingVaryIsNotReusedWhenANominatedHeaderAppears() async throws {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let auth = FixtureImageAuthorization(owner)
    let cache = PausedImageByteCache()
    var starts = await cache.started().makeAsyncIterator()
    let wire = transport(
      try imageFixture(), headers: ["Cache-Control": "max-age=60", "Vary": "origin"])
    let loader = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let value = try request(access: .account(owner))
    let first = try await loader.load(value)
    try #require(first.cacheWritePending)
    _ = try #require(await starts.next())
    await auth.setHeaders(["Origin": "https://example.invalid"])
    #expect(try await loader.preview(value) == nil)
    await #expect(throws: ImageLoadError.self) {
      try await loader.load(request(policy: .cacheOnly, access: .account(owner)))
    }
    #expect(await cache.writes == 0)
    #expect(await wire.requests.count == 1)
    await cache.finish()
    await loader.waitForCacheWrites()
    #expect(first.cacheWrite?.state == .saved)
    #expect(try await loader.preview(value) == nil)
  }

  @Test func cachedImagesWithoutVaryDoNotNeedANewAuthorizedRequest() async throws {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let auth = FixtureImageAuthorization(owner)
    let cache = FixtureByteCache()
    let bytes = try imageFixture()
    let wire = transport(bytes, headers: ["Cache-Control": "max-age=0"])
    let loader = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let value = try request(access: .account(owner))
    _ = try await loader.load(value)
    await loader.waitForCacheWrites()
    #expect(await cache.values.values.first == bytes)
    await auth.failRequests()
    #expect(try await loader.preview(value)?.source == .memory)
    let restarted = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    #expect(try await restarted.preview(value)?.source == .disk)
    for reader in [loader, restarted] {
      let offline = try await reader.load(request(policy: .cacheOnly, access: .account(owner)))
      #expect(offline.source == .memory && offline.isStale)
    }
    #expect(await wire.requests.count == 1)
  }

  @Test func absentVaryFieldsRemainAvailableForStaleOfflinePreview() async throws {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let auth = FixtureImageAuthorization(owner)
    let cache = FixtureByteCache()
    let wire = transport(
      try imageFixture(), headers: ["Cache-Control": "max-age=0", "Vary": "origin, X-Absent"])
    let loader = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let value = try request(access: .account(owner))
    let first = try await loader.load(value)
    await loader.waitForCacheWrites()
    try #require(first.cacheWrite?.state == .saved)
    let preview = try #require(try await loader.preview(value))
    #expect(preview.source == .memory && preview.isStale)
    let restarted = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let diskPreview = try #require(try await restarted.preview(value))
    #expect(diskPreview.source == .disk && diskPreview.isStale)
    for reader in [loader, restarted] {
      let offline = try await reader.load(request(policy: .cacheOnly, access: .account(owner)))
      #expect(offline.source == .memory && offline.isStale)
    }
    #expect(await wire.requests.count == 1)
    #expect(try await loader.load(value).source == .network)
    await loader.waitForCacheWrites()
    #expect(await wire.requests.count == 2)
    await auth.setHeaders(["Origin": "https://example.invalid"])
    for reader in [loader, restarted] {
      #expect(try await reader.preview(value) == nil)
      await #expect(throws: ImageLoadError.self) {
        try await reader.load(request(policy: .cacheOnly, access: .account(owner)))
      }
    }
    #expect(await wire.requests.count == 2)
  }

  @Test func varyChecksHeadersOnTheFinalRedirectedRequest() async throws {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let auth = FixtureImageAuthorization(
      owner, headers: ["Origin": "https://example.invalid"], headerPath: "/final.jpg")
    let bytes = try imageFixture()
    let cache = FixtureByteCache()
    let wire = FixtureImageTransport { request in
      let url = try #require(request.url)
      if url.path != "/final.jpg" {
        return NetworkResponse(url: url, status: 302, headers: ["Location": "/final.jpg"])
      }
      return NetworkResponse(
        url: url, status: 200, headers: ["Cache-Control": "max-age=60", "Vary": "origin"],
        body: bytes)
    }
    let loader = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let value = try request(access: .account(owner))
    #expect(try await loader.load(value).cacheWrite == nil)
    #expect(try await loader.load(value).source == .network)
    await loader.waitForCacheWrites()
    #expect(await wire.requests.count == 4)
    #expect(await wire.requests.first?.value(forHTTPHeaderField: "Origin") == nil)
    #expect(
      await wire.requests.last?.value(forHTTPHeaderField: "Origin") == "https://example.invalid")
    #expect(await cache.values.isEmpty)
  }

  @Test func imageLimitsMemoryBudgetScalesWithPhysicalMemoryAndClampsToBounds() {
    let gigabyte: UInt64 = 1_024 * 1_024 * 1_024
    let megabyte = 1_024 * 1_024
    #expect(ImageLimits().memoryBytes == 64 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: 0) == 64 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: 2 * gigabyte) == 64 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: 4 * gigabyte) == 64 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: 6 * gigabyte) == 96 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: 8 * gigabyte) == 128 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: 12 * gigabyte) == 192 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: 16 * gigabyte) == 192 * megabyte)
    #expect(ImageLimits.memoryBytes(forPhysicalMemory: UInt64.max) == 192 * megabyte)
  }

  @Test(.timeLimit(.minutes(1)))
  func memoryPressureClearDropsMemoryCacheWhilePreservingDiskCacheAndInFlightLoads() async throws {
    actor GateTransport: HTTPTransport {
      private let bytes: Data
      private var held: CheckedContinuation<NetworkResponse, any Error>?
      private var heldURL: URL?
      private var enteredWaiter: CheckedContinuation<Void, Never>?
      private var hasEntered = false
      init(_ bytes: Data) { self.bytes = bytes }
      func waitForInFlightRequest() async {
        if hasEntered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
      }
      func releaseInFlightRequest() {
        guard let held, let heldURL else { return }
        self.held = nil
        self.heldURL = nil
        held.resume(
          returning: NetworkResponse(
            url: heldURL, status: 200, headers: ["Cache-Control": "max-age=60"], body: bytes))
      }
      func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
        try await send(request, maximumBytes: maximumBytes, priority: .normal)
      }
      func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
        -> NetworkResponse
      {
        let url = try #require(request.url)
        if url.path.contains("inflight-b") {
          return try await withCheckedThrowingContinuation { continuation in
            held = continuation
            heldURL = url
            hasEntered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
          }
        }
        return NetworkResponse(
          url: url, status: 200, headers: ["Cache-Control": "max-age=60"], body: bytes)
      }
    }

    let bytes = try imageFixture()
    let cache = FixtureByteCache()
    let wire = GateTransport(bytes)
    let loader = try ImageLoader(transport: wire, cache: cache)
    func makeRequest(_ path: String, policy: ImageCachePolicy = .useCache) throws -> ImageRequest {
      ImageRequest(
        resource: try ImageVariantResolver.resolve(
          #require(URL(string: "https://pbs.twimg.com/media/\(path)?format=jpg&name=small"))),
        access: .publicResource, preference: .explicit(.small), environment: wifi,
        maximumDimension: 100, priority: .background, cachePolicy: policy)
    }

    // Load image A to completion and wait for its disk write.
    let requestA = try makeRequest("cache-a")
    let firstA = try await loader.load(requestA)
    #expect(firstA.source == .network)
    await loader.waitForCacheWrites()
    #expect(try await loader.load(makeRequest("cache-a", policy: .cacheOnly)).source == .memory)

    // Start an in-flight load for image B and hold it on the transport.
    let requestB = try makeRequest("inflight-b")
    let loadB = Task { try await loader.load(requestB) }
    await wire.waitForInFlightRequest()

    // Memory pressure clears the decoded memory cache without cancelling B or touching disk.
    await loader.clearMemory(cancelInFlight: false)
    let afterWarningA = try await loader.load(makeRequest("cache-a", policy: .cacheOnly))
    #expect(afterWarningA.source == .disk)
    #expect(await cache.values.count == 1)

    await wire.releaseInFlightRequest()
    let completedB = try await loadB.value
    #expect(completedB.source == .network)
    await loader.waitForCacheWrites()
  }

  @Test(.timeLimit(.minutes(1)))
  func eightConcurrentReloadConsumersShareOneTransferDecodeDiskWriteAndReceipt() async throws {
    let decoder = PausedImageDecoder()
    let wire = transport(try imageFixture(), suspended: true)
    let cache = FixtureByteCache()
    let loader = try ImageLoader(transport: wire, cache: cache, decoder: decoder)
    let transfers = await loader.transferObservations()
    let decodes = await loader.decodeObservations()
    let started = await wire.started()
    let ready = await decoder.ready()
    let value = try request(policy: .reload)
    let tasks = (0..<8).map { _ in Task { try await loader.load(value) } }
    for await state in transfers where state.waiters == 8 { break }
    for await count in started where count == 1 { break }
    try await wire.release()
    for await state in decodes where state.consumers == 8 { break }
    for await _ in ready { break }
    #expect(await decoder.calls == 1)
    await decoder.finish()
    var results: [LoadedImage] = []
    for task in tasks { results.append(try await task.value) }
    await loader.waitForCacheWrites()
    let sharedReceipt = try #require(results.first?.cacheWrite)
    #expect(await wire.requests.count == 1)
    #expect(await decoder.calls == 1)
    #expect(await cache.writes == 1)
    #expect(sharedReceipt.state == .saved)
    #expect(results.count == 8)
    #expect(
      results.allSatisfy {
        $0.source == .network && $0.cacheWrite === sharedReceipt && $0.cacheWrite?.state == .saved
      })
  }

  @Test(.timeLimit(.minutes(1)))
  func lateConsumerFromSameTransferReusesCompletedReceiptWithoutDroppingHigherResolution()
    async throws
  {
    let wire = transport(
      Data([1, 2, 3, 4]), suspended: true, headers: ["Cache-Control": "max-age=60"])
    let decoder = KeyedPausedImageDecoder(pausedDimension: 400)
    let cache = FixtureByteCache()
    let loader = try ImageLoader(transport: wire, cache: cache, decoder: decoder)
    let transfers = await loader.transferObservations()
    let started = await wire.started()
    var decodeStarts = await decoder.started().makeAsyncIterator()
    let lowRequest = try request(policy: .reload, dimension: 100)
    let highRequest = try request(policy: .reload, dimension: 400)
    let low = Task { try await loader.load(lowRequest) }
    let high = Task { try await loader.load(highRequest) }
    for await state in transfers where state.waiters == 2 { break }
    for await count in started where count == 1 { break }
    try await wire.release()
    let lowLoaded = try await low.value
    await loader.waitForCacheWrites()
    #expect(lowLoaded.cacheWrite?.state == .saved)
    #expect(await cache.writes == 1)
    var highCall: Int?
    while let event = await decodeStarts.next() {
      if event.dimension == 400 {
        highCall = event.call
        break
      }
    }
    await decoder.finish(try #require(highCall))
    let highLoaded = try await high.value
    await loader.waitForCacheWrites()
    #expect(await wire.requests.count == 1)
    #expect(await cache.writes == 1)
    #expect(lowLoaded.cacheWrite === highLoaded.cacheWrite)
    #expect(highLoaded.cacheWrite?.state == .saved)
    let cachedHigh = try await loader.load(request(policy: .cacheOnly, dimension: 400))
    #expect(cachedHigh.source == .memory && cachedHigh.decoded.requestedMaximumDimension == 400)
  }

  @Test(.timeLimit(.minutes(1)))
  func independentSameLengthReloadDoesNotCoalesceDecodeOrCacheWriteAndReplacesStaleMemory()
    async throws
  {
    let firstBytes = Data([1, 2, 3, 4])
    let secondBytes = Data([2, 2, 3, 4])
    let thirdBytes = Data([3, 2, 3, 4])
    try #require(firstBytes.count == secondBytes.count && secondBytes.count == thirdBytes.count)
    let highReload = try request(policy: .reload, dimension: 400)
    let lowReload = try request(policy: .reload, dimension: 100)
    let candidate = try #require(highReload.resource.candidate(for: .small))
    let key = ImageLoader.key(highReload, candidate)
    let wire = SequenceImageTransport([
      NetworkResponse(
        url: candidate.url, status: 200, headers: ["Cache-Control": "max-age=60"], body: firstBytes),
      NetworkResponse(
        url: candidate.url, status: 200, headers: ["Cache-Control": "max-age=60"], body: secondBytes
      ),
      NetworkResponse(
        url: candidate.url, status: 200, headers: ["Cache-Control": "max-age=60"], body: thirdBytes),
    ])
    let decoder = KeyedPausedImageDecoder()
    let cache = FixtureByteCache()
    let loader = try ImageLoader(transport: wire, cache: cache, decoder: decoder)
    var decodeStarts = await decoder.started().makeAsyncIterator()
    let first = Task { try await loader.load(highReload) }
    let firstEvent = try #require(await decodeStarts.next())
    #expect(firstEvent.call == 1 && firstEvent.marker == 1)
    let second = Task { try await loader.load(highReload) }
    let secondEvent = try #require(await decodeStarts.next())
    #expect(secondEvent.call == 2 && secondEvent.marker == 2)
    #expect(await wire.requests == 2)
    #expect(await decoder.calls == 2)
    await decoder.finish(1)
    let firstLoaded = try await first.value
    await loader.waitForCacheWrites()
    #expect(firstLoaded.decoded.sourceWidth == 100 && firstLoaded.cacheWrite?.state == .saved)
    #expect(await cache.writes == 1)
    #expect(await cache.values[key] == firstBytes)
    await decoder.finish(2)
    let secondLoaded = try await second.value
    await loader.waitForCacheWrites()
    #expect(secondLoaded.decoded.sourceWidth == 200 && secondLoaded.cacheWrite?.state == .saved)
    #expect(firstLoaded.cacheWrite !== secondLoaded.cacheWrite)
    #expect(await cache.writes == 2)
    #expect(await cache.values[key] == secondBytes)
    // A lower-resolution reload replaces stale higher-resolution memory for the same key.
    let third = Task { try await loader.load(lowReload) }
    let thirdEvent = try #require(await decodeStarts.next())
    #expect(thirdEvent.call == 3 && thirdEvent.marker == 3 && thirdEvent.dimension == 100)
    await decoder.finish(3)
    let thirdLoaded = try await third.value
    await loader.waitForCacheWrites()
    #expect(thirdLoaded.decoded.sourceWidth == 300 && thirdLoaded.cacheWrite?.state == .saved)
    #expect(await cache.writes == 3)
    #expect(await cache.values[key] == thirdBytes)
    let refreshedTask = Task { try await loader.load(request(policy: .useCache, dimension: 400)) }
    let fourthEvent = try #require(await decodeStarts.next())
    #expect(fourthEvent.call == 4 && fourthEvent.marker == 3 && fourthEvent.dimension == 400)
    await decoder.finish(4)
    let refreshed = try await refreshedTask.value
    #expect(refreshed.source == .disk && refreshed.decoded.sourceWidth == 300)
  }

  @Test(.timeLimit(.minutes(1)))
  func cancelledConcurrentConsumersNeverBlockSurvivorsOrPersistWhenAllCancel() async throws {
    let bytes = try imageFixture()
    let wire = transport(bytes, suspended: true)
    let decoder = PausedImageDecoder()
    let cache = FixtureByteCache()
    let loader = try ImageLoader(transport: wire, cache: cache, decoder: decoder)
    let transfers = await loader.transferObservations()
    var decodeEvents = await loader.decodeObservations().makeAsyncIterator()
    let started = await wire.started()
    let ready = await decoder.ready()
    let value = try request(policy: .reload)
    let tasks = (0..<8).map { _ in Task { try await loader.load(value) } }
    for await state in transfers where state.waiters == 8 { break }
    for await count in started where count == 1 { break }
    for index in 0..<3 {
      tasks[index].cancel()
      await #expect(throws: CancellationError.self) { try await tasks[index].value }
    }
    try await wire.release()
    while let state = await decodeEvents.next() { if state.consumers == 5 { break } }
    for await _ in ready { break }
    #expect(await decoder.calls == 1)
    for index in 3..<5 {
      tasks[index].cancel()
      await #expect(throws: CancellationError.self) { try await tasks[index].value }
    }
    while let state = await decodeEvents.next() { if state.consumers == 3 { break } }
    await decoder.finish()
    var survivors: [LoadedImage] = []
    for index in 5..<8 { survivors.append(try await tasks[index].value) }
    await loader.waitForCacheWrites()
    let sharedReceipt = try #require(survivors.first?.cacheWrite)
    #expect(await wire.requests.count == 1)
    #expect(await decoder.calls == 1)
    #expect(await cache.writes == 1)
    #expect(
      survivors.allSatisfy {
        $0.source == .network && $0.cacheWrite === sharedReceipt && $0.cacheWrite?.state == .saved
      })

    let cancelledWire = transport(bytes, suspended: true)
    let cancelledDecoder = PausedImageDecoder()
    let cancelledCache = FixtureByteCache()
    let cancelledLoader = try ImageLoader(
      transport: cancelledWire, cache: cancelledCache, decoder: cancelledDecoder)
    let cancelledTransfers = await cancelledLoader.transferObservations()
    let cancelledDecodes = await cancelledLoader.decodeObservations()
    let cancelledStarted = await cancelledWire.started()
    let cancelledReady = await cancelledDecoder.ready()
    let doomed = (0..<4).map { _ in Task { try await cancelledLoader.load(value) } }
    for await state in cancelledTransfers where state.waiters == 4 { break }
    for await count in cancelledStarted where count == 1 { break }
    try await cancelledWire.release()
    for await state in cancelledDecodes where state.consumers == 4 { break }
    for await _ in cancelledReady { break }
    for task in doomed { task.cancel() }
    for task in doomed { await #expect(throws: CancellationError.self) { try await task.value } }
    await cancelledDecoder.finish()
    await cancelledLoader.waitForCacheWrites()
    #expect(await cancelledCache.writes == 0)
    await #expect(throws: ImageLoadError.self) {
      try await cancelledLoader.load(request(policy: .cacheOnly))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func concurrentConsumersAcrossAccountsOrNoStoreRespectIsolationBoundaries() async throws {
    let ownerA = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
    let ownerB = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
    let auth = MultiAccountImageAuthorization([ownerA, ownerB])
    let bytes = try imageFixture()
    let wire = transport(bytes, suspended: true)
    let cache = FixtureByteCache()
    let loader = try ImageLoader(transport: wire, cache: cache, authorization: auth)
    let transfers = await loader.transferObservations()
    let started = await wire.started()
    let requestA = try request(policy: .reload, access: .account(ownerA))
    let requestB = try request(policy: .reload, access: .account(ownerB))
    let taskA = Task { try await loader.load(requestA) }
    let taskB = Task { try await loader.load(requestB) }
    for await state in transfers where state.flights == 2 && state.waiters == 2 { break }
    for await count in started where count == 2 { break }
    try await wire.release()
    let loadedA = try await taskA.value
    let loadedB = try await taskB.value
    await loader.waitForCacheWrites()
    #expect(await wire.requests.count == 2)
    #expect(await cache.writes == 2)
    #expect(loadedA.cacheWrite !== loadedB.cacheWrite)
    #expect(loadedA.cacheWrite?.state == .saved && loadedB.cacheWrite?.state == .saved)
    #expect(await cache.values.count == 2)

    let noStoreWire = transport(bytes, suspended: true, headers: ["Cache-Control": "no-store"])
    let noStoreDecoder = PausedImageDecoder()
    let noStoreCache = FixtureByteCache()
    let noStoreLoader = try ImageLoader(
      transport: noStoreWire, cache: noStoreCache, decoder: noStoreDecoder)
    let noStoreTransfers = await noStoreLoader.transferObservations()
    let noStoreDecodes = await noStoreLoader.decodeObservations()
    let noStoreStarted = await noStoreWire.started()
    let noStoreReady = await noStoreDecoder.ready()
    let value = try request(policy: .reload)
    let tasks = (0..<8).map { _ in Task { try await noStoreLoader.load(value) } }
    for await state in noStoreTransfers where state.waiters == 8 { break }
    for await count in noStoreStarted where count == 1 { break }
    try await noStoreWire.release()
    for await state in noStoreDecodes where state.consumers == 8 { break }
    for await _ in noStoreReady { break }
    await noStoreDecoder.finish()
    var results: [LoadedImage] = []
    for task in tasks { results.append(try await task.value) }
    await noStoreLoader.waitForCacheWrites()
    #expect(await noStoreWire.requests.count == 1)
    #expect(await noStoreDecoder.calls == 1)
    #expect(await noStoreCache.writes == 0)
    #expect(await noStoreCache.removals == 1)
    #expect(results.count == 8)
    #expect(results.allSatisfy { $0.source == .network && $0.cacheWrite == nil })
  }

  @Test(.timeLimit(.minutes(1)))
  func eightConcurrentDiskHitConsumersShareOneDiskLoadAcrossPreviewLoadAndSizes() async throws {
    let bytes = try imageFixture(width: 400, height: 200)
    let avatar100 = try avatarRequest(id: "hit", policy: .cacheOnly, dimension: 100)
    let avatar200 = try avatarRequest(id: "hit", policy: .cacheOnly, dimension: 200)
    let candidate = try #require(avatar100.resource.candidates.first)
    let key = ImageLoader.key(avatar100, candidate)
    let cache = PausedLoadByteCache(pauseLoads: true)
    try await cache.store(bytes, for: key)
    let wire = transport(bytes)
    let loader = try ImageLoader(transport: wire, cache: cache)
    let diskReads = await loader.diskReadObservations()
    var loadEvents = await cache.loadEvents().makeAsyncIterator()

    let previews = (0..<4).map { _ in Task { try await loader.preview(avatar100) } }
    let loads100 = (0..<2).map { _ in Task { try await loader.load(avatar100) } }
    let loads200 = (0..<2).map { _ in Task { try await loader.load(avatar200) } }

    for await state in diskReads where state.flights == 1 && state.waiters == 8 { break }
    let firstLoad = try #require(await loadEvents.next())
    #expect(firstLoad.id == 1 && firstLoad.key == key)
    #expect(await cache.loads == 1)

    await cache.releaseLoad(firstLoad.id)

    var previewResults: [LoadedImage] = []
    for task in previews { previewResults.append(try #require(await task.value)) }
    var results100: [LoadedImage] = []
    for task in loads100 { results100.append(try await task.value) }
    var results200: [LoadedImage] = []
    for task in loads200 { results200.append(try await task.value) }

    #expect(await cache.loads == 1)
    #expect(await wire.requests.isEmpty)
    #expect(
      previewResults.allSatisfy {
        $0.source == .disk && !$0.isStale && $0.decoded.requestedMaximumDimension == 100
      })
    #expect(
      results100.allSatisfy {
        $0.source == .disk && !$0.isStale && $0.decoded.requestedMaximumDimension == 100
      })
    #expect(
      results200.allSatisfy {
        $0.source == .disk && !$0.isStale && $0.decoded.requestedMaximumDimension == 200
      })

    // A stale disk entry still shares one read between preview (allowStale) and load (!allowStale)
    // while each caller applies its own staleness rule independently.
    let staleAvatar = try avatarRequest(id: "stale", policy: .useCache, dimension: 100)
    let staleCandidate = try #require(staleAvatar.resource.candidates.first)
    let staleKey = ImageLoader.key(staleAvatar, staleCandidate)
    try await cache.store(bytes, for: staleKey, maxAge: -60)
    let staleReads = await loader.diskReadObservations()
    let stalePreview = Task { try await loader.preview(staleAvatar) }
    let freshLoad = Task { try await loader.load(staleAvatar) }
    for await state in staleReads where state.flights == 1 && state.waiters == 2 { break }
    let staleLoad = try #require(await loadEvents.next())
    #expect(staleLoad.id == 2 && staleLoad.key == staleKey)
    #expect(await cache.loads == 2)
    await cache.releaseLoad(staleLoad.id)

    let staleResult = try #require(await stalePreview.value)
    let networkResult = try await freshLoad.value
    await loader.waitForCacheWrites()
    #expect(staleResult.source == .disk && staleResult.isStale)
    #expect(networkResult.source == .network && !networkResult.isStale)
    #expect(await cache.loads == 2)
    #expect(await wire.requests.count == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func eightConcurrentDiskMissAndHitConsumersSurvivePartialCancellationAndCancelWhenAllLeave()
    async throws
  {
    let bytes = try imageFixture(width: 400, height: 200)
    let missAvatar = try avatarRequest(id: "miss", policy: .cacheOnly, dimension: 100)
    let missCandidate = try #require(missAvatar.resource.candidates.first)
    let missKey = ImageLoader.key(missAvatar, missCandidate)
    let cache = PausedLoadByteCache(pauseLoads: true)
    let loader = try ImageLoader(transport: transport(bytes), cache: cache)
    var missReads = await loader.diskReadObservations().makeAsyncIterator()
    var loadEvents = await cache.loadEvents().makeAsyncIterator()

    // Eight concurrent disk misses share one cache.load; cancelling three keeps the five survivors.
    let missTasks = (0..<8).map { _ in Task { try await loader.preview(missAvatar) } }
    while let state = await missReads.next() {
      if state.flights == 1 && state.waiters == 8 { break }
    }
    let missLoad = try #require(await loadEvents.next())
    #expect(missLoad.id == 1 && missLoad.key == missKey)
    #expect(await cache.loads == 1)

    for index in 0..<3 {
      missTasks[index].cancel()
      await #expect(throws: CancellationError.self) { try await missTasks[index].value }
    }
    while let state = await missReads.next() {
      if state.flights == 1 && state.waiters == 5 { break }
    }
    #expect(await cache.loads == 1)

    await cache.releaseLoad(missLoad.id)
    for index in 3..<8 {
      #expect(try await missTasks[index].value == nil)
    }
    #expect(await cache.loads == 1)

    // Miss coalescing never retains a negative cache after the flight ends.
    try await cache.store(bytes, for: missKey)
    await cache.setPauseLoads(false)
    let laterHit = try #require(try await loader.preview(missAvatar))
    #expect(laterHit.source == .disk)
    #expect(await cache.loads == 2)

    // Eight concurrent disk hits survive partial cancellation without re-reading disk.
    let hitAvatar = try avatarRequest(id: "hit-cancel", policy: .cacheOnly, dimension: 100)
    let hitCandidate = try #require(hitAvatar.resource.candidates.first)
    let hitKey = ImageLoader.key(hitAvatar, hitCandidate)
    let hitCache = PausedLoadByteCache(pauseLoads: true)
    try await hitCache.store(bytes, for: hitKey)
    let hitLoader = try ImageLoader(
      transport: transport(bytes), cache: hitCache, limits: ImageLimits(memoryBytes: 0))
    var hitReads = await hitLoader.diskReadObservations().makeAsyncIterator()
    var hitLoadEvents = await hitCache.loadEvents().makeAsyncIterator()
    let hitTasks = (0..<8).map { _ in Task { try await hitLoader.load(hitAvatar) } }
    while let state = await hitReads.next() {
      if state.flights == 1 && state.waiters == 8 { break }
    }
    let hitLoad = try #require(await hitLoadEvents.next())
    #expect(hitLoad.id == 1 && hitLoad.key == hitKey)
    for index in 0..<3 {
      hitTasks[index].cancel()
      await #expect(throws: CancellationError.self) { try await hitTasks[index].value }
    }
    while let state = await hitReads.next() {
      if state.flights == 1 && state.waiters == 5 { break }
    }
    await hitCache.releaseLoad(hitLoad.id)
    for index in 3..<8 {
      #expect(try await hitTasks[index].value.source == .disk)
    }
    #expect(await hitCache.loads == 1)

    // Cancelling every waiter cancels the underlying disk load flight.
    let cancelledStream = await hitCache.cancelledLoadEvents()
    let doomed = (0..<4).map { _ in Task { try await hitLoader.load(hitAvatar) } }
    while let state = await hitReads.next() {
      if state.flights == 1 && state.waiters == 4 { break }
    }
    let doomedLoad = try #require(await hitLoadEvents.next())
    #expect(doomedLoad.id == 2)
    for task in doomed { task.cancel() }
    for task in doomed {
      await #expect(throws: CancellationError.self) { try await task.value }
    }
    while let state = await hitReads.next() {
      if state.flights == 0 && state.waiters == 0 { break }
    }
    for await count in cancelledStream where count == 1 { break }
    #expect(await hitCache.cancelledLoads == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func diskReadCoalescingIsolatesAccountsSessionsClearOverwritesAndNoStoreDeletes() async throws {
    let v1 = try imageFixture(width: 200, height: 100)
    let v2 = try imageFixture(width: 400, height: 200)

    // Distinct accounts and distinct session generations never share a disk read flight.
    let ownerA1 = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
    let ownerA2 = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 2)
    let ownerB1 = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
    let auth = MultiSessionImageAuthorization([ownerA1, ownerA2, ownerB1])
    let authCache = PausedLoadByteCache(pauseLoads: true)
    let authLoader = try ImageLoader(
      transport: transport(v1), cache: authCache, authorization: auth)
    let authReads = await authLoader.diskReadObservations()
    var authLoadEvents = await authCache.loadEvents().makeAsyncIterator()
    let reqA1 = try avatarRequest(id: "isolated", access: .account(ownerA1))
    let reqA2 = try avatarRequest(id: "isolated", access: .account(ownerA2))
    let reqB1 = try avatarRequest(id: "isolated", access: .account(ownerB1))
    let taskA1 = Task { try await authLoader.preview(reqA1) }
    let taskA2 = Task { try await authLoader.preview(reqA2) }
    let taskB1 = Task { try await authLoader.preview(reqB1) }
    for await state in authReads where state.flights == 3 && state.waiters == 3 { break }
    for _ in 0..<3 { _ = try #require(await authLoadEvents.next()) }
    #expect(await authCache.loads == 3)
    await authCache.releaseAllLoads()
    #expect(try await taskA1.value == nil)
    #expect(try await taskA2.value == nil)
    #expect(try await taskB1.value == nil)

    // A scoped clear advances cache epochs and diskGeneration so post-clear reads never join
    // an older pre-clear disk read flight.
    let clearCache = PausedLoadByteCache(pauseLoads: true)
    let clearAvatar = try avatarRequest(id: "clear", policy: .cacheOnly, dimension: 400)
    let clearCandidate = try #require(clearAvatar.resource.candidates.first)
    let clearKey = ImageLoader.key(clearAvatar, clearCandidate)
    try await clearCache.store(v1, for: clearKey)
    let clearLoader = try ImageLoader(transport: transport(v2), cache: clearCache)
    var clearReads = await clearLoader.diskReadObservations().makeAsyncIterator()
    var clearLoadEvents = await clearCache.loadEvents().makeAsyncIterator()
    let beforeClear = Task { try await clearLoader.preview(clearAvatar) }
    while let state = await clearReads.next() {
      if state.flights == 1 && state.waiters == 1 { break }
    }
    let clearLoad1 = try #require(await clearLoadEvents.next())
    #expect(clearLoad1.id == 1)
    await clearLoader.clearMemory(scope: .publicResource)
    try await clearCache.store(v2, for: clearKey)
    let afterClear = Task { try await clearLoader.preview(clearAvatar) }
    while let state = await clearReads.next() {
      if state.flights == 2 && state.waiters == 2 { break }
    }
    let clearLoad2 = try #require(await clearLoadEvents.next())
    #expect(clearLoad2.id == 2)
    await clearCache.releaseLoad(clearLoad2.id)
    let afterClearResult = try #require(await afterClear.value)
    #expect(afterClearResult.source == .disk && afterClearResult.decoded.sourceWidth == 400)
    await clearCache.releaseLoad(clearLoad1.id)
    let beforeClearResult = try #require(await beforeClear.value)
    #expect(beforeClearResult.source == .disk && beforeClearResult.decoded.sourceWidth == 200)
    let remembered = try #require(try await clearLoader.preview(clearAvatar))
    #expect(remembered.source == .memory && remembered.decoded.sourceWidth == 400)
    #expect(await clearCache.loads == 2)

    // Reads during an in-flight disk write bypass coalescing conservatively; once the write
    // finishes, new concurrent reads coalesce with each other on the new diskGeneration without
    // joining an older pre-overwrite flight.
    let overwriteCache = PausedLoadByteCache(pauseLoads: true, pauseStores: false)
    let overwriteReload = try avatarRequest(id: "overwrite", policy: .reload, dimension: 100)
    let overwriteRead = try avatarRequest(id: "overwrite", policy: .cacheOnly, dimension: 400)
    let overwriteCandidate = try #require(overwriteRead.resource.candidates.first)
    let overwriteKey = ImageLoader.key(overwriteRead, overwriteCandidate)
    try await overwriteCache.store(v1, for: overwriteKey)
    await overwriteCache.setPauseStores(true)
    let overwriteLoader = try ImageLoader(
      transport: transport(v2), cache: overwriteCache, limits: ImageLimits(memoryBytes: 0))
    var overwriteReads = await overwriteLoader.diskReadObservations().makeAsyncIterator()
    var overwriteLoadEvents = await overwriteCache.loadEvents().makeAsyncIterator()
    var overwriteStoreEvents = await overwriteCache.storeEvents().makeAsyncIterator()

    let preOverwrite = Task { try await overwriteLoader.load(overwriteRead) }
    while let state = await overwriteReads.next() {
      if state.flights == 1 && state.waiters == 1 { break }
    }
    let oLoad1 = try #require(await overwriteLoadEvents.next())
    #expect(oLoad1.id == 1)

    let reloaded = try await overwriteLoader.load(overwriteReload)
    #expect(reloaded.source == .network && reloaded.cacheWritePending)
    _ = try #require(await overwriteStoreEvents.next())

    let duringWriteA = Task { try await overwriteLoader.load(overwriteRead) }
    let duringWriteB = Task { try await overwriteLoader.load(overwriteRead) }
    let oLoad2 = try #require(await overwriteLoadEvents.next())
    let oLoad3 = try #require(await overwriteLoadEvents.next())
    #expect(oLoad2.id == 2 && oLoad3.id == 3)
    #expect(await overwriteCache.loads == 3)
    await overwriteCache.releaseLoad(oLoad2.id)
    await overwriteCache.releaseLoad(oLoad3.id)
    #expect(try await duringWriteA.value.source == .disk)
    #expect(try await duringWriteB.value.source == .disk)

    await overwriteCache.releaseStore()
    await overwriteLoader.waitForCacheWrites()

    let postOverwriteA = Task { try await overwriteLoader.load(overwriteRead) }
    let postOverwriteB = Task { try await overwriteLoader.load(overwriteRead) }
    while let state = await overwriteReads.next() {
      if state.flights == 2 && state.waiters == 3 { break }
    }
    let oLoad4 = try #require(await overwriteLoadEvents.next())
    #expect(oLoad4.id == 4)
    #expect(await overwriteCache.loads == 4)
    await overwriteCache.releaseLoad(oLoad4.id)
    let postResultA = try await postOverwriteA.value
    let postResultB = try await postOverwriteB.value
    #expect(postResultA.source == .disk && postResultA.decoded.sourceWidth == 400)
    #expect(postResultB.source == .disk && postResultB.decoded.sourceWidth == 400)
    await overwriteCache.releaseLoad(oLoad1.id)
    let preResult = try await preOverwrite.value
    #expect(preResult.source == .disk && preResult.decoded.sourceWidth == 200)
    #expect(await overwriteCache.loads == 4)

    // A no-store reload removing disk bytes isolates both in-flight and post-delete disk reads
    // from an earlier pre-delete flight.
    let deleteCache = PausedLoadByteCache(pauseLoads: true, pauseRemovals: true)
    let deleteRead = try avatarRequest(id: "nostore", policy: .cacheOnly, dimension: 400)
    let deleteReload = try avatarRequest(id: "nostore", policy: .reload, dimension: 400)
    let deleteCandidate = try #require(deleteRead.resource.candidates.first)
    let deleteKey = ImageLoader.key(deleteRead, deleteCandidate)
    try await deleteCache.store(v1, for: deleteKey)
    let deleteLoader = try ImageLoader(
      transport: transport(v2, headers: ["Cache-Control": "no-store"]), cache: deleteCache,
      limits: ImageLimits(memoryBytes: 0))
    var deleteReads = await deleteLoader.diskReadObservations().makeAsyncIterator()
    var deleteLoadEvents = await deleteCache.loadEvents().makeAsyncIterator()
    var deleteRemovalEvents = await deleteCache.removalEvents().makeAsyncIterator()

    let preDelete = Task { try await deleteLoader.load(deleteRead) }
    while let state = await deleteReads.next() {
      if state.flights == 1 && state.waiters == 1 { break }
    }
    let dLoad1 = try #require(await deleteLoadEvents.next())
    #expect(dLoad1.id == 1)

    let noStoreTask = Task { try await deleteLoader.load(deleteReload) }
    _ = try #require(await deleteRemovalEvents.next())

    let duringDelete = Task { try await deleteLoader.load(deleteRead) }
    let dLoad2 = try #require(await deleteLoadEvents.next())
    #expect(dLoad2.id == 2)
    await deleteCache.releaseLoad(dLoad2.id)
    #expect(try await duringDelete.value.source == .disk)

    await deleteCache.releaseRemoval()
    let noStoreResult = try await noStoreTask.value
    #expect(noStoreResult.source == .network && noStoreResult.cacheWrite == nil)

    let postDelete = Task { try await deleteLoader.preview(deleteRead) }
    while let state = await deleteReads.next() {
      if state.flights == 2 && state.waiters == 2 { break }
    }
    let dLoad3 = try #require(await deleteLoadEvents.next())
    #expect(dLoad3.id == 3)
    await deleteCache.releaseLoad(dLoad3.id)
    #expect(try await postDelete.value == nil)

    await deleteCache.releaseLoad(dLoad1.id)
    #expect(try await preDelete.value.decoded.sourceWidth == 200)
    #expect(await deleteCache.values[deleteKey] == nil)
    #expect(await deleteCache.loads == 3)
  }

  @Test(.timeLimit(.minutes(1)))
  func concurrentDiskVaryReadsShareOneUnpackedBufferAndRespectGenerationOrdering() async throws {
    let v1Payload = Data([1]) + Data(repeating: 0x41, count: 1_024)
    let v2Payload = Data([2]) + Data(repeating: 0x42, count: 1_024)
    let plainPayload = Data([3]) + Data(repeating: 0x43, count: 1_024)
    let v1Framed = try ImageLoader.CachedBytes(data: v1Payload, varyFields: ["origin"]).encoded()
    let v2Framed = try ImageLoader.CachedBytes(data: v2Payload, varyFields: ["origin"]).encoded()
    let plainAddress = unsafe plainPayload.withUnsafeBytes { bytes in
      UInt(bitPattern: bytes.baseAddress)
    }

    let cache = PausedLoadByteCache(pauseLoads: true)
    let decoder = KeyedPausedImageDecoder()
    let wire = transport(
      v2Payload, headers: ["Cache-Control": "max-age=60", "Vary": "origin"])
    let loader = try ImageLoader(transport: wire, cache: cache, decoder: decoder)
    var loadEvents = await cache.loadEvents().makeAsyncIterator()
    var decodeStarts = await decoder.started().makeAsyncIterator()

    // Concurrent Vary disk consumers across different sizes share one off-actor unpacked buffer
    // with startIndex == 0 while held live simultaneously inside the blocking decoder.
    let vary100 = try avatarRequest(id: "vary-shared", policy: .cacheOnly, dimension: 100)
    let vary200 = try avatarRequest(id: "vary-shared", policy: .cacheOnly, dimension: 200)
    let varyKey = ImageLoader.key(vary100, try #require(vary100.resource.candidates.first))
    try await cache.store(v1Framed, for: varyKey)
    let varyReads = await loader.diskReadObservations()
    let varyDecodes = await loader.decodeObservations()

    let previews100 = (0..<2).map { _ in Task { try await loader.preview(vary100) } }
    let loads100 = (0..<2).map { _ in Task { try await loader.load(vary100) } }
    let loads200 = (0..<4).map { _ in Task { try await loader.load(vary200) } }

    for await state in varyReads where state.flights == 1 && state.waiters == 8 { break }
    let varyLoad = try #require(await loadEvents.next())
    #expect(varyLoad.id == 1 && varyLoad.key == varyKey)
    await cache.releaseLoad(varyLoad.id)

    let firstDecode = try #require(await decodeStarts.next())
    let secondDecode = try #require(await decodeStarts.next())
    for await state in varyDecodes where state.running == 2 && state.consumers == 8 { break }
    #expect(Set([firstDecode.dimension, secondDecode.dimension]) == [100, 200])
    #expect(firstDecode.marker == 1 && secondDecode.marker == 1)
    #expect(firstDecode.startIndex == 0 && secondDecode.startIndex == 0)
    #expect(firstDecode.byteCount == v1Payload.count && secondDecode.byteCount == v1Payload.count)
    #expect(
      firstDecode.bufferAddress != 0 && firstDecode.bufferAddress == secondDecode.bufferAddress)

    await decoder.finish(firstDecode.call)
    await decoder.finish(secondDecode.call)
    for task in previews100 {
      let loaded = try #require(await task.value)
      #expect(
        loaded.source == .disk && loaded.decoded.sourceWidth == 100
          && loaded.decoded.requestedMaximumDimension == 100)
    }
    for task in loads100 {
      let loaded = try await task.value
      #expect(
        loaded.source == .disk && loaded.decoded.sourceWidth == 100
          && loaded.decoded.requestedMaximumDimension == 100)
    }
    for task in loads200 {
      let loaded = try await task.value
      #expect(
        loaded.source == .disk && loaded.decoded.sourceWidth == 100
          && loaded.decoded.requestedMaximumDimension == 200)
    }
    #expect(await cache.loads == 1)
    #expect(await decoder.calls == 2)

    // Plain (non-Vary) disk bytes pass straight through with zero extra copy and startIndex == 0.
    let plain100 = try avatarRequest(id: "plain-shared", policy: .cacheOnly, dimension: 100)
    let plain200 = try avatarRequest(id: "plain-shared", policy: .cacheOnly, dimension: 200)
    let plainKey = ImageLoader.key(plain100, try #require(plain100.resource.candidates.first))
    try await cache.store(plainPayload, for: plainKey)
    let plainReads = await loader.diskReadObservations()

    let plainTask100 = Task { try await loader.load(plain100) }
    let plainTask200 = Task { try await loader.load(plain200) }
    for await state in plainReads where state.flights == 1 && state.waiters == 2 { break }
    let plainLoad = try #require(await loadEvents.next())
    await cache.releaseLoad(plainLoad.id)

    let plainDecode1 = try #require(await decodeStarts.next())
    let plainDecode2 = try #require(await decodeStarts.next())
    #expect(Set([plainDecode1.dimension, plainDecode2.dimension]) == [100, 200])
    #expect(plainDecode1.startIndex == 0 && plainDecode2.startIndex == 0)
    #expect(
      plainDecode1.bufferAddress == plainAddress && plainDecode2.bufferAddress == plainAddress)
    await decoder.finish(plainDecode1.call)
    await decoder.finish(plainDecode2.call)
    #expect(try await plainTask100.value.decoded.sourceWidth == 300)
    #expect(try await plainTask200.value.decoded.sourceWidth == 300)
    #expect(plainPayload.count == 1_025)

    // An older Vary disk decode finishing after a newer Vary reload never overwrites newer cache.
    let orderRead = try avatarRequest(id: "vary-order", policy: .cacheOnly, dimension: 400)
    let orderReload = try avatarRequest(id: "vary-order", policy: .reload, dimension: 400)
    let orderKey = ImageLoader.key(orderRead, try #require(orderRead.resource.candidates.first))
    try await cache.store(v1Framed, for: orderKey)
    let oldTask = Task { try await loader.load(orderRead) }
    let orderLoad = try #require(await loadEvents.next())
    await cache.releaseLoad(orderLoad.id)
    let oldDecode = try #require(await decodeStarts.next())
    #expect(oldDecode.marker == 1 && oldDecode.startIndex == 0)

    let newTask = Task { try await loader.load(orderReload) }
    let newDecode = try #require(await decodeStarts.next())
    #expect(newDecode.marker == 2 && newDecode.startIndex == 0)
    #expect(newDecode.bufferAddress != oldDecode.bufferAddress)
    await decoder.finish(newDecode.call)
    #expect(try await newTask.value.decoded.sourceWidth == 200)
    await loader.waitForCacheWrites()

    await decoder.finish(oldDecode.call)
    #expect(try await oldTask.value.decoded.sourceWidth == 100)
    await loader.waitForCacheWrites()
    #expect(await cache.values[orderKey] == v2Framed)
    #expect(try await loader.preview(orderRead)?.decoded.sourceWidth == 200)

    // A pre-overwrite corrupt Vary read cannot delete newer disk data across a generation change,
    // while a current-generation corrupt Vary flight cleans up once for concurrent waiters.
    let corruptFramed = ImageLoader.CachedBytes.prefix + Data([1, 0, 9, 0x61])
    let corruptGenRead = try avatarRequest(
      id: "vary-corrupt-gen", policy: .cacheOnly, dimension: 400)
    let corruptGenReload = try avatarRequest(
      id: "vary-corrupt-gen", policy: .reload, dimension: 400)
    let corruptGenKey = ImageLoader.key(
      corruptGenRead, try #require(corruptGenRead.resource.candidates.first))
    try await cache.store(corruptFramed, for: corruptGenKey)
    let corruptGenReads = await loader.diskReadObservations()
    let staleCorrupt = Task { try await loader.preview(corruptGenRead) }
    for await state in corruptGenReads where state.flights == 1 && state.waiters == 1 { break }
    let corruptGenLoad = try #require(await loadEvents.next())

    let replacement = Task { try await loader.load(corruptGenReload) }
    let replacementDecode = try #require(await decodeStarts.next())
    await decoder.finish(replacementDecode.call)
    #expect(try await replacement.value.decoded.sourceWidth == 200)
    await loader.waitForCacheWrites()

    await cache.releaseLoad(corruptGenLoad.id)
    #expect(try await staleCorrupt.value == nil)
    #expect(await cache.removals == 0)
    #expect(await cache.values[corruptGenKey] == v2Framed)

    let corruptSharedReq = try avatarRequest(
      id: "vary-corrupt-shared", policy: .cacheOnly, dimension: 100)
    let corruptSharedKey = ImageLoader.key(
      corruptSharedReq, try #require(corruptSharedReq.resource.candidates.first))
    try await cache.store(corruptFramed, for: corruptSharedKey)
    let corruptSharedReads = await loader.diskReadObservations()
    let corruptA = Task { try await loader.preview(corruptSharedReq) }
    let corruptB = Task { try await loader.preview(corruptSharedReq) }
    for await state in corruptSharedReads where state.flights == 1 && state.waiters == 2 { break }
    let corruptSharedLoad = try #require(await loadEvents.next())
    await cache.releaseLoad(corruptSharedLoad.id)
    #expect(try await corruptA.value == nil)
    #expect(try await corruptB.value == nil)
    #expect(await cache.removals == 1)
    #expect(await cache.values[corruptSharedKey] == nil)

    // Stale Vary disk bytes still share one read between preview (allowStale) and load (!allowStale).
    let stalePreviewReq = try avatarRequest(id: "vary-stale", policy: .useCache, dimension: 100)
    let staleLoadReq = try avatarRequest(id: "vary-stale", policy: .useCache, dimension: 200)
    let staleKey = ImageLoader.key(
      stalePreviewReq, try #require(stalePreviewReq.resource.candidates.first))
    try await cache.store(v1Framed, for: staleKey, maxAge: -60)
    let staleReads = await loader.diskReadObservations()
    let stalePreviewTask = Task { try await loader.preview(stalePreviewReq) }
    let freshLoadTask = Task { try await loader.load(staleLoadReq) }
    for await state in staleReads where state.flights == 1 && state.waiters == 2 { break }
    let staleLoad = try #require(await loadEvents.next())
    await cache.releaseLoad(staleLoad.id)

    let staleDecode1 = try #require(await decodeStarts.next())
    let staleDecode2 = try #require(await decodeStarts.next())
    #expect(Set([staleDecode1.marker, staleDecode2.marker]) == [1, 2])
    await decoder.finish(staleDecode1.call)
    await decoder.finish(staleDecode2.call)
    let stalePreviewResult = try #require(await stalePreviewTask.value)
    let freshLoadResult = try await freshLoadTask.value
    await loader.waitForCacheWrites()
    #expect(
      stalePreviewResult.source == .disk && stalePreviewResult.isStale
        && stalePreviewResult.decoded.sourceWidth == 100)
    #expect(
      freshLoadResult.source == .network && !freshLoadResult.isStale
        && freshLoadResult.decoded.sourceWidth == 200)
  }

  @Test(.timeLimit(.minutes(1)))
  func cancellingClearIsolatesNetworkFlightsByScopeWhileNonCancellingClearPreservesSharing()
    async throws
  {
    let v1 = try imageFixture(width: 200, height: 100)
    let v2 = try imageFixture(width: 400, height: 200)

    // Scoped cancelling clear isolates only the cleared scope's post-clear network flight, so an
    // older transfer cannot satisfy or write back to post-clear callers, while another scope keeps
    // sharing its in-flight transfer and write receipt.
    let ownerA = AccountRef(id: AccountID(userID: "clear-a"), sessionGeneration: 1)
    let ownerB = AccountRef(id: AccountID(userID: "clear-b"), sessionGeneration: 1)
    let scopedAuth = MultiAccountImageAuthorization([ownerA, ownerB])
    let scopedCache = FixtureByteCache()
    let scopedWire = KeyedPausedImageTransport()
    let scopedLoader = try ImageLoader(
      transport: scopedWire, cache: scopedCache, authorization: scopedAuth)
    var scopedTransfers = await scopedLoader.transferObservations().makeAsyncIterator()
    var scopedEvents = await scopedWire.started().makeAsyncIterator()

    let reqA = try avatarRequest(id: "net-clear", access: .account(ownerA), dimension: 400)
    let reqB = try avatarRequest(id: "net-clear", access: .account(ownerB), dimension: 400)
    let keyA = ImageLoader.key(reqA, try #require(reqA.resource.candidates.first))
    let preClearA = Task { try await scopedLoader.load(reqA) }
    let preClearB = Task { try await scopedLoader.load(reqB) }
    while let state = await scopedTransfers.next() {
      if state.flights == 2 && state.waiters == 2 { break }
    }
    let started1 = try #require(await scopedEvents.next())
    let started2 = try #require(await scopedEvents.next())
    let idA1 = try #require(
      [started1, started2].first { $0.cookie?.contains("clear-a") == true }?.id)
    let idB1 = try #require(
      [started1, started2].first { $0.cookie?.contains("clear-b") == true }?.id)

    await scopedLoader.clearMemory(scope: .account(ownerA.id), cancelInFlight: true)
    let postClearA = Task { try await scopedLoader.load(reqA) }
    let sharedB = Task { try await scopedLoader.load(reqB) }
    while let state = await scopedTransfers.next() {
      if state.flights == 3 && state.waiters == 4 { break }
    }
    let started3 = try #require(await scopedEvents.next())
    #expect(started3.cookie?.contains("clear-a") == true)
    #expect(await scopedWire.requests == 3)

    // Releasing the pre-clear transfer first never satisfies postClearA or writes v1 to cache.
    await scopedWire.release(idA1, body: v1)
    let preClearAResult = try await preClearA.value
    await scopedLoader.waitForCacheWrites()
    #expect(
      preClearAResult.source == .network && preClearAResult.decoded.sourceWidth == 200
        && preClearAResult.cacheWrite == nil)
    #expect(await scopedCache.values[keyA] == nil)
    #expect(try await scopedLoader.preview(reqA) == nil)

    await scopedWire.release(started3.id, body: v2)
    let postClearAResult = try await postClearA.value
    await scopedLoader.waitForCacheWrites()
    #expect(
      postClearAResult.source == .network && postClearAResult.decoded.sourceWidth == 400
        && postClearAResult.cacheWrite?.state == .saved)
    #expect(await scopedCache.values[keyA] == v2)
    #expect(try await scopedLoader.preview(reqA)?.decoded.sourceWidth == 400)

    await scopedWire.release(idB1, body: v2)
    let preClearBResult = try await preClearB.value
    let sharedBResult = try await sharedB.value
    await scopedLoader.waitForCacheWrites()
    #expect(
      preClearBResult.source == .network && sharedBResult.source == .network
        && preClearBResult.cacheWrite === sharedBResult.cacheWrite
        && preClearBResult.cacheWrite?.state == .saved)
    #expect(await scopedWire.requests == 3)
    #expect(await scopedCache.writes == 2)

    // Global cancelling clear also separates post-clear flights and prevents an older late
    // transfer from overwriting the newer cached image.
    let globalCache = FixtureByteCache()
    let globalWire = KeyedPausedImageTransport()
    let globalLoader = try ImageLoader(transport: globalWire, cache: globalCache)
    var globalTransfers = await globalLoader.transferObservations().makeAsyncIterator()
    var globalEvents = await globalWire.started().makeAsyncIterator()
    let publicReq = try avatarRequest(id: "net-global", dimension: 400)
    let publicKey = ImageLoader.key(publicReq, try #require(publicReq.resource.candidates.first))

    let preGlobal = Task { try await globalLoader.load(publicReq) }
    while let state = await globalTransfers.next() {
      if state.flights == 1 && state.waiters == 1 { break }
    }
    let global1 = try #require(await globalEvents.next())

    await globalLoader.clearMemory(cancelInFlight: true)
    let postGlobal = Task { try await globalLoader.load(publicReq) }
    while let state = await globalTransfers.next() {
      if state.flights == 2 && state.waiters == 2 { break }
    }
    let global2 = try #require(await globalEvents.next())
    #expect(await globalWire.requests == 2)

    await globalWire.release(global2.id, body: v2)
    let postGlobalResult = try await postGlobal.value
    await globalLoader.waitForCacheWrites()
    #expect(
      postGlobalResult.decoded.sourceWidth == 400 && postGlobalResult.cacheWrite?.state == .saved)

    await globalWire.release(global1.id, body: v1)
    let preGlobalResult = try await preGlobal.value
    await globalLoader.waitForCacheWrites()
    #expect(preGlobalResult.decoded.sourceWidth == 200 && preGlobalResult.cacheWrite == nil)
    #expect(await globalCache.writes == 1)
    #expect(await globalCache.values[publicKey] == v2)
    #expect(try await globalLoader.preview(publicReq)?.decoded.sourceWidth == 400)

    // Non-cancelling clears (scoped or global) keep epochs intact so concurrent callers still share
    // the existing in-flight transfer and cache-write receipt.
    let keepCache = FixtureByteCache()
    let keepWire = KeyedPausedImageTransport()
    let keepLoader = try ImageLoader(transport: keepWire, cache: keepCache)
    var keepTransfers = await keepLoader.transferObservations().makeAsyncIterator()
    var keepEvents = await keepWire.started().makeAsyncIterator()

    let keepFirst = Task { try await keepLoader.load(publicReq) }
    while let state = await keepTransfers.next() {
      if state.flights == 1 && state.waiters == 1 { break }
    }
    let keepStarted = try #require(await keepEvents.next())

    await keepLoader.clearMemory(scope: .publicResource, cancelInFlight: false)
    await keepLoader.clearMemory(cancelInFlight: false)
    let keepSecond = Task { try await keepLoader.load(publicReq) }
    while let state = await keepTransfers.next() {
      if state.flights == 1 && state.waiters == 2 { break }
    }
    #expect(await keepWire.requests == 1)

    await keepWire.release(keepStarted.id, body: v2)
    let keepFirstResult = try await keepFirst.value
    let keepSecondResult = try await keepSecond.value
    await keepLoader.waitForCacheWrites()
    #expect(
      keepFirstResult.source == .network && keepSecondResult.source == .network
        && keepFirstResult.cacheWrite === keepSecondResult.cacheWrite
        && keepFirstResult.cacheWrite?.state == .saved)
    #expect(await keepWire.requests == 1)
    #expect(await keepCache.writes == 1)
  }

}
