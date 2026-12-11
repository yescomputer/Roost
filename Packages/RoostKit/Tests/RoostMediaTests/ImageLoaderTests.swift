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

}
