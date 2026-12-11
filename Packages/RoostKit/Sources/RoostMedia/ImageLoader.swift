import Foundation
import OSLog
import RoostIdentity
public import RoostNetworking

/// One `Image` interval per media transport attempt, for Instruments: `timingSummary` only.
private let imageSignposter = OSSignposter(
  subsystem: RoostAppIdentity.namespace, category: "network")

/// Coordinates image fetching, memory/disk caching and shared decoding per authorization scope.
/// Decoded display never blocks on optional disk-cache writes (which are byte-bounded in the
/// background), cache clearing drains in-flight writes before resetting epochs, and existing
/// higher-quality cached variants can satisfy lower-quality requests without refetching.
public actor ImageLoader: ImageLoading {
  private final class Box: NSObject {
    let value: DecodedImage
    let expiresAt: Date
    let varyFields: [String]
    init(_ value: DecodedImage, expiresAt: Date, varyFields: [String]) {
      self.value = value
      self.expiresAt = expiresAt
      self.varyFields = varyFields
    }
  }
  /// A memory-cache key compared by value, so a lookup hashes no digest.
  private final class MemoryKey: NSObject {
    let key: MediaByteKey
    let dimension: Int
    init(_ key: MediaByteKey, _ dimension: Int) {
      self.key = key
      self.dimension = dimension
    }
    override var hash: Int {
      var hasher = Hasher()
      hasher.combine(key)
      hasher.combine(dimension)
      return hasher.finalize()
    }
    override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? MemoryKey else { return false }
      return other.dimension == dimension && other.key == key
    }
  }
  /// Disk bytes with Vary metadata are framed as: the prefix, a field count byte, then per field
  /// a two-byte big-endian length and its UTF-8 name, then the image bytes. The metadata contains
  /// field names, never request values; plain bytes need no envelope.
  struct CachedBytes: Sendable, Equatable {
    static let prefix = Data("RoostImageVary2\n".utf8)
    let data: Data
    let varyFields: [String]
    func encoded() throws -> Data {
      if varyFields.isEmpty { return data }
      guard varyFields.count <= 32 else { throw ImageLoadError.invalidRequest }
      var output = Self.prefix
      output.append(UInt8(varyFields.count))
      for field in varyFields {
        let name = Data(field.utf8)
        guard name.count <= 1_024 else { throw ImageLoadError.invalidRequest }
        output.append(UInt8(name.count >> 8))
        output.append(UInt8(name.count & 0xFF))
        output.append(name)
      }
      output.append(data)
      return output
    }
    static func decode(_ data: Data) throws -> Self {
      guard data.starts(with: prefix) else { return Self(data: data, varyFields: []) }
      var index = data.startIndex + prefix.count
      func take(_ count: Int) throws -> Data {
        guard count >= 0, data.endIndex - index >= count else {
          throw ImageLoadError.invalidRequest
        }
        defer { index += count }
        return data[index..<index + count]
      }
      let count = Int(try take(1).first ?? 0)
      var fields: [String] = []
      for _ in 0..<count {
        let length = try take(2)
        let size = Int(length[length.startIndex]) << 8 | Int(length[length.startIndex + 1])
        guard let name = String(data: try take(size), encoding: .utf8), !name.isEmpty else {
          throw ImageLoadError.invalidRequest
        }
        fields.append(name)
      }
      guard !fields.isEmpty else { throw ImageLoadError.invalidRequest }
      return Self(data: Data(data[index...]), varyFields: fields)
    }
  }
  /// Foreground loads and prefetches of the same bytes share one transfer.
  private struct FlightKey: Hashable, Sendable {
    let url: URL
    let access: ImageAccess
    let credential: CredentialRef?
    let headers: [String]
  }
  private let transport: any HTTPTransport
  private let cache: any MediaByteCaching
  private let authorization: any ImageAuthorizing
  private let decodes: ImageDecodeCoordinator
  private let limits: ImageLimits
  private let memory = NSCache<MemoryKey, Box>()
  /// Sizes stored per key. NSCache evicts on its own; missing objects are dropped when a lookup
  /// meets them, and the whole index is swept only when it has doubled since the last sweep.
  private var memoryKeys: [MediaByteKey: Set<Int>] = [:]
  private var memorySweepThreshold = 1_024
  private let reads = ReadCoalescer<FlightKey>()
  private struct PendingCacheWrite: Sendable {
    let key: MediaByteKey
    let task: Task<Void, Never>
    let bytes: Int
    let image: DecodedImage
    let expiresAt: Date
    let receipt: ImageCacheWrite
    let varyFields: [String]
  }
  private var pendingWrites: [UUID: PendingCacheWrite] = [:]
  private var latestWrites: [MediaByteKey: UUID] = [:]
  private var cacheEpoch = UUID()
  private var scopeEpochs: [MediaCacheScope: UUID] = [:]
  private var pendingWriteBytes = 0

  public init(
    transport: any HTTPTransport, cache: any MediaByteCaching,
    authorization: any ImageAuthorizing = PublicImageAuthorization(),
    decoder: any ImageDecoding = ImageIODecoder(), limits: ImageLimits = ImageLimits()
  ) throws {
    try limits.validate()
    self.transport = transport
    self.cache = cache
    self.authorization = authorization
    decodes = ImageDecodeCoordinator(decoder: decoder, limits: limits)
    self.limits = limits
    memory.totalCostLimit = limits.memoryBytes
  }

  /// Checks session currency without waiting behind this actor's loads and decodes.
  public nonisolated func validateAccess(_ access: ImageAccess) async throws {
    try await authorization.validate(access, credential: nil)
  }

  public func load(_ request: ImageRequest) async throws -> LoadedImage {
    try await load(request, afterPreviewMiss: false)
  }

  /// `afterPreviewMiss` reports that `preview` just found nothing for this request. Preview
  /// accepts any quality and stale bytes, so the disk index is not searched a second time.
  public func load(_ request: ImageRequest, afterPreviewMiss: Bool) async throws -> LoadedImage {
    let startedEpoch = cacheEpoch
    let scope: MediaCacheScope = request.access.owner.map { .account($0.id) } ?? .publicResource
    let startedScopeEpoch = scopeEpochs[scope]
    try validate(request)
    try await authorization.validate(request.access, credential: nil)
    try Task.checkCancellation()
    let desired = request.preference.resolved(environment: request.environment)
    guard let candidate = request.resource.candidate(for: desired) else {
      throw ImageLoadError.unavailable
    }
    if request.cachePolicy != .reload,
      let cached = try await cached(
        request, minimum: request.cachePolicy == .cacheOnly ? nil : candidate.quality,
        allowStale: request.cachePolicy == .cacheOnly, searchDisk: !afterPreviewMiss)
    {
      return cached
    }
    if request.cachePolicy == .cacheOnly { throw ImageLoadError.cacheMiss }
    // The fetch validates the credential after its last suspension.
    let (response, credential, requestHeaderNames) = try await fetch(
      candidate.url, request: request)
    guard response.status == 200 else { throw ImageLoadError.http(response.status) }
    let key = Self.key(request, candidate)
    let decoded = try await decodes.decode(
      response.body, maximumDimension: request.maximumDimension,
      access: request.access, credential: credential, resource: key, priority: request.priority,
      fromNetwork: true)
    try await authorization.validate(request.access, credential: credential)
    try Task.checkCancellation()
    let directives = (response.headers["cache-control"] ?? "").lowercased().split(separator: ",")
      .map { $0.trimmingCharacters(in: .whitespaces) }
    let names = directives.map {
      $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
    }
    let privateResponse = names.contains("private")
    let requiresValidation = names.contains {
      ["no-cache", "must-revalidate", "proxy-revalidate"].contains($0)
    }
    // Only absent Vary fields are supported; reuse checks the current authorized request too.
    let varyFields = (response.headers["vary"] ?? "").split(separator: ",")
      .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
      .filter { !$0.isEmpty }
    let unsupportedVary = varyFields.contains {
      $0 == "*" || requestHeaderNames.contains($0)
    }
    let mayCache =
      !names.contains("no-store") && !requiresValidation && !unsupportedVary
      && !(privateResponse && request.access == .publicResource)
    var cacheWrite: ImageCacheWrite?
    if mayCache, startedEpoch == cacheEpoch, startedScopeEpoch == scopeEpochs[scope] {
      let maxAge = ImageCacheFreshness.maxAge(response)
      // Memory reuse does not wait for the disk write; the stored lifetime replaces this one.
      remember(
        decoded, key: key,
        expiresAt: maxAge.map { Date().addingTimeInterval($0) } ?? .distantFuture,
        varyFields: varyFields)
      cacheWrite = persist(
        response.body, decoded: decoded, key: key, access: request.access,
        credential: credential, maxAge: maxAge, varyFields: varyFields)
    } else if !mayCache {
      if let previous = latestWrites.removeValue(forKey: key), let pending = pendingWrites[previous]
      {
        pending.task.cancel()
        await pending.task.value
      }
      forget(key)
      try? await cache.remove(key, owner: request.access.owner)
      try await authorization.validate(request.access, credential: credential)
      try Task.checkCancellation()
    }
    return LoadedImage(
      decoded: decoded, candidate: candidate, source: .network, isStale: false,
      cacheWrite: cacheWrite)
  }

  private func persist(
    _ data: Data, decoded: DecodedImage, key: MediaByteKey, access: ImageAccess,
    credential: CredentialRef?, maxAge: TimeInterval?, varyFields: [String]
  ) -> ImageCacheWrite {
    if let previous = latestWrites[key] { pendingWrites[previous]?.task.cancel() }
    let id = UUID()
    let receipt = ImageCacheWrite()
    let encoded: Data
    do {
      encoded = try CachedBytes(data: data, varyFields: varyFields).encoded()
    } catch {
      receipt.complete(.failed)
      return receipt
    }
    let cost = encoded.count.addingReportingOverflow(decoded.byteCost)
    guard !cost.overflow, cost.partialValue <= limits.maximumPendingCacheBytes - pendingWriteBytes
    else {
      receipt.complete(.skipped)
      return receipt
    }
    let task = Task(priority: .utility) { [weak self, cache, authorization] in
      do {
        try await authorization.validate(access, credential: credential)
        try Task.checkCancellation()
        let stored = try await cache.store(encoded, for: key, owner: access.owner, maxAge: maxAge)
        try await authorization.validate(access, credential: credential)
        try Task.checkCancellation()
        receipt.complete(.saved)
        await self?.completeWrite(
          key, id: id, image: decoded, expiresAt: stored.expiresAt, varyFields: varyFields)
      } catch is CancellationError {
        receipt.complete(.cancelled)
        await self?.completeWrite(key, id: id)
      } catch {
        receipt.complete(.failed)
        await self?.completeWrite(key, id: id)
      }
    }
    pendingWrites[id] = PendingCacheWrite(
      key: key, task: task, bytes: cost.partialValue, image: decoded,
      expiresAt: maxAge.map { Date().addingTimeInterval($0) } ?? .distantFuture,
      receipt: receipt, varyFields: varyFields)
    pendingWriteBytes += cost.partialValue
    latestWrites[key] = id
    return receipt
  }
  private func completeWrite(
    _ key: MediaByteKey, id: UUID, image: DecodedImage? = nil, expiresAt: Date? = nil,
    varyFields: [String] = []
  ) async {
    if let work = pendingWrites.removeValue(forKey: id) { pendingWriteBytes -= work.bytes }
    guard latestWrites[key] == id else { return }
    latestWrites.removeValue(forKey: key)
    if let image, let expiresAt {
      remember(image, key: key, expiresAt: expiresAt, varyFields: varyFields)
    }
  }
  /// Waits for the writes already scheduled, useful at controlled shutdowns and in tests.
  public func waitForCacheWrites() async {
    let tasks = pendingWrites.values.map(\.task)
    for task in tasks { await task.value }
  }
  deinit { for work in pendingWrites.values { work.task.cancel() } }

  /// A separate thumbnail result can be displayed while load requests a larger final image.
  public func preview(_ request: ImageRequest) async throws -> LoadedImage? {
    try validate(request)
    try await authorization.validate(request.access, credential: nil)
    return try await cached(request, minimum: nil, allowStale: true, searchDisk: true)
  }
  private func validate(_ request: ImageRequest) throws {
    try Task.checkCancellation()
    guard request.maximumDimension > 0, request.maximumDimension <= limits.maximumDecodedDimension,
      !request.resource.candidates.isEmpty
    else { throw ImageLoadError.invalidRequest }
    if request.resource.family == .directMessage, request.access == .publicResource {
      throw ImageLoadError.authenticationRequired
    }
  }
  static func key(_ request: ImageRequest, _ candidate: ImageCandidate) -> MediaByteKey {
    let scope: MediaCacheScope
    switch request.access {
    case .publicResource: scope = .publicResource
    case .account(let owner): scope = .account(owner.id)
    }
    let variant: String
    if request.resource.family == .pbsParameters || request.resource.family == .pbsSuffix,
      let quality = candidate.quality
    {
      variant = "pbs:" + quality.pbsName
    } else {
      variant = candidate.url.absoluteString
    }
    return MediaByteKey(scope: scope, resource: request.resource.identity, variant: variant)
  }
  /// Memory first across every eligible candidate, then disk. Callers validate access just
  /// before this; a memory answer that needs no suspension is covered by that validation.
  private func cached(
    _ request: ImageRequest, minimum: ImageQuality?, allowStale: Bool, searchDisk: Bool
  ) async throws -> LoadedImage? {
    let startedEpoch = cacheEpoch
    let scope: MediaCacheScope = request.access.owner.map { .account($0.id) } ?? .publicResource
    let startedScopeEpoch = scopeEpochs[scope]
    let candidates = request.resource.candidates.filter { candidate in
      guard let minimum, let quality = candidate.quality else { return true }
      return quality >= minimum
    }.sorted { ($0.quality?.rawValue ?? -1) > ($1.quality?.rawValue ?? -1) }
    try Task.checkCancellation()
    for candidate in candidates {
      if let hit = try await memoryHit(request, candidate: candidate, allowStale: allowStale) {
        return hit
      }
    }
    guard searchDisk else { return nil }
    for candidate in candidates {
      try Task.checkCancellation()
      let key = Self.key(request, candidate)
      let entry: MediaCachedBytes?
      do {
        entry = try await cache.load(key, owner: request.access.owner)
      } catch is CancellationError {
        throw CancellationError()
      } catch { continue }
      guard let entry, allowStale || entry.expiresAt > Date() else { continue }
      guard let bytes = try? CachedBytes.decode(entry.data) else {
        try? await cache.remove(key, owner: request.access.owner)
        continue
      }
      guard try await allowsVaryReuse(bytes.varyFields, url: candidate.url, access: request.access)
      else { continue }
      let decoded: DecodedImage
      do {
        decoded = try await decodes.decode(
          bytes.data, maximumDimension: request.maximumDimension,
          access: request.access, credential: nil, resource: key, priority: request.priority)
      } catch is CancellationError { throw CancellationError() } catch {
        // Undecodable bytes are how a damaged blob is found; the index entry goes with it.
        try? await cache.remove(key, owner: request.access.owner)
        continue
      }
      try await authorization.validate(request.access, credential: nil)
      try Task.checkCancellation()
      guard allowStale || entry.expiresAt > Date() else { continue }
      if startedEpoch == cacheEpoch, startedScopeEpoch == scopeEpochs[scope] {
        remember(decoded, key: key, expiresAt: entry.expiresAt, varyFields: bytes.varyFields)
      }
      return LoadedImage(
        decoded: decoded, candidate: candidate, source: .disk, cacheWriteFailed: false,
        isStale: entry.expiresAt <= Date())
    }
    return nil
  }
  private func memoryHit(_ request: ImageRequest, candidate: ImageCandidate, allowStale: Bool)
    async throws -> LoadedImage?
  {
    let key = Self.key(request, candidate)
    if let id = latestWrites[key], let pending = pendingWrites[id],
      mayReuse(pending, request: request, allowStale: allowStale),
      try await reusable(pending.varyFields, url: candidate.url, access: request.access),
      latestWrites[key] == id, mayReuse(pending, request: request, allowStale: allowStale)
    {
      return LoadedImage(
        decoded: pending.image, candidate: candidate, source: .memory,
        isStale: pending.expiresAt <= Date(), cacheWrite: pending.receipt)
    }
    if let box = remembered(
      key, maximumDimension: request.maximumDimension, allowStale: allowStale),
      try await reusable(box.varyFields, url: candidate.url, access: request.access),
      allowStale || box.expiresAt > Date()
    {
      return LoadedImage(
        decoded: box.value, candidate: candidate, source: .memory, cacheWriteFailed: false,
        isStale: box.expiresAt <= Date())
    }
    return nil
  }
  /// Vary reuse without suspension when the authorization declares its header names; otherwise
  /// a current authorized request is built and access is checked again after it.
  private func reusable(_ fields: [String], url: URL, access: ImageAccess) async throws -> Bool {
    if fields.isEmpty { return true }
    if fields.contains("*") { return false }
    if let names = authorization.staticRequestHeaderNames(access) {
      return Set(fields).isDisjoint(with: names)
    }
    guard try await allowsVaryReuse(fields, url: url, access: access) else { return false }
    try await authorization.validate(access, credential: nil)
    try Task.checkCancellation()
    return true
  }
  private func allowsVaryReuse(_ fields: [String], url: URL, access: ImageAccess) async throws
    -> Bool
  {
    if fields.isEmpty { return true }
    if fields.contains("*") { return false }
    if let names = authorization.staticRequestHeaderNames(access) {
      return Set(fields).isDisjoint(with: names)
    }
    let authorized = try await authorizedRequest(url: url, access: access)
    return Set(fields).isDisjoint(with: Self.headerNames(authorized.request))
  }
  private func mayReuse(
    _ pending: PendingCacheWrite, request: ImageRequest, allowStale: Bool
  ) -> Bool {
    !pending.task.isCancelled && [.pending, .saved].contains(pending.receipt.state)
      && (allowStale || pending.expiresAt > Date())
      && (pending.image.requestedMaximumDimension >= request.maximumDimension
        || pending.image.isFullResolution)
  }

  private func remembered(_ key: MediaByteKey, maximumDimension: Int, allowStale: Bool) -> Box? {
    guard let sizes = memoryKeys[key] else { return nil }
    var evicted: [Int] = []
    defer {
      if !evicted.isEmpty {
        let live = sizes.subtracting(evicted)
        memoryKeys[key] = live.isEmpty ? nil : live
      }
    }
    for size in sizes.sorted() {
      guard let box = memory.object(forKey: MemoryKey(key, size)) else {
        evicted.append(size)
        continue
      }
      if allowStale || box.expiresAt > Date(),
        size >= maximumDimension || box.value.isFullResolution
      {
        return box
      }
    }
    return nil
  }
  private func remember(
    _ value: DecodedImage, key: MediaByteKey, expiresAt: Date, varyFields: [String]
  ) {
    guard limits.memoryBytes > 0, value.byteCost <= limits.memoryBytes else { return }
    memory.setObject(
      Box(value, expiresAt: expiresAt, varyFields: varyFields),
      forKey: MemoryKey(key, value.requestedMaximumDimension), cost: value.byteCost)
    memoryKeys[key, default: []].insert(value.requestedMaximumDimension)
    if memoryKeys.count > memorySweepThreshold {
      // NSCache evicts independently; drop index entries whose objects are gone.
      for (key, sizes) in memoryKeys {
        let live = sizes.filter { memory.object(forKey: MemoryKey(key, $0)) != nil }
        memoryKeys[key] = live.isEmpty ? nil : live
      }
      memorySweepThreshold = max(1_024, memoryKeys.count * 2)
    }
  }
  private func forget(_ key: MediaByteKey) {
    latestWrites.removeValue(forKey: key)
    for work in pendingWrites.values where work.key == key { work.task.cancel() }
    for size in memoryKeys.removeValue(forKey: key) ?? [] {
      memory.removeObject(forKey: MemoryKey(key, size))
    }
  }
  func transferObservations() async -> AsyncStream<CoalescerStatistics> {
    await reads.observations()
  }
  func decodeObservations() async -> AsyncStream<ImageDecodeStatistics> {
    await decodes.observations()
  }

  public func clearMemory(scope: MediaCacheScope? = nil, cancelInFlight: Bool = true) async {
    if cancelInFlight {
      if let scope {
        scopeEpochs[scope] = UUID()
      } else {
        cacheEpoch = UUID()
        scopeEpochs.removeAll()
      }
      await decodes.invalidate(scope: scope)
      let tasks = pendingWrites.values.filter { scope == nil || $0.key.scope == scope }.map(\.task)
      for task in tasks { task.cancel() }
      for task in tasks { await task.value }
      for key in Array(memoryKeys.keys) where scope == nil || key.scope == scope { forget(key) }
    } else if let scope {
      for key in Array(memoryKeys.keys) where key.scope == scope {
        for size in memoryKeys.removeValue(forKey: key) ?? [] {
          memory.removeObject(forKey: MemoryKey(key, size))
        }
      }
    } else {
      memory.removeAllObjects()
      memoryKeys.removeAll()
    }
  }

  private func fetch(_ initial: URL, request: ImageRequest) async throws -> (
    NetworkResponse, CredentialRef?, Set<String>
  ) {
    var url = initial
    var initialHeaderNames: Set<String> = []
    for attempt in 0...limits.maximumRedirects {
      let authorized = try await authorizedRequest(url: url, access: request.access)
      let wire = authorized.request
      if attempt == 0 { initialHeaderNames = Self.headerNames(wire) }
      let key = FlightKey(
        url: url, access: request.access, credential: authorized.credential,
        headers: (wire.allHTTPHeaderFields ?? [:]).map { $0.key.lowercased() + "\u{0}" + $0.value }
          .sorted())
      let response = try await reads.perform(key: key) { [transport, limits, wire] in
        let started = Date()
        let signpost = imageSignposter.beginInterval("Image", id: imageSignposter.makeSignpostID())
        let response: NetworkResponse
        do {
          response = try await transport.send(
            wire, maximumBytes: limits.maximumEncodedBytes, priority: request.priority)
        } catch {
          imageSignposter.endInterval(
            "Image", signpost, "\(Task.isCancelled ? "cancelled" : "failed", privacy: .public)")
          throw error
        }
        imageSignposter.endInterval(
          "Image", signpost, "\(response.timingSummary, privacy: .public)")
        return NetworkResponse(
          url: response.url, status: response.status, headers: response.headers,
          body: response.body, timings: response.timings,
          requestStartedAt: response.requestStartedAt ?? started,
          responseReceivedAt: response.responseReceivedAt ?? Date())
      }
      try await authorization.validate(request.access, credential: authorized.credential)
      try Task.checkCancellation()
      guard response.body.count <= limits.maximumEncodedBytes else {
        throw ImageLoadError.oversizedImage
      }
      if [301, 302, 303, 307, 308].contains(response.status) {
        guard attempt < limits.maximumRedirects else { throw ImageLoadError.tooManyRedirects }
        guard let location = response.headers["location"],
          let target = URL(string: location, relativeTo: url)?.absoluteURL
        else { throw ImageLoadError.invalidRedirect }
        try MediaURL.validate(target)
        guard try await authorization.allowsRedirect(from: url, to: target, access: request.access)
        else {
          throw ImageLoadError.invalidRedirect
        }
        url = target
      } else {
        return (response, authorized.credential, initialHeaderNames.union(Self.headerNames(wire)))
      }
    }
    throw ImageLoadError.tooManyRedirects
  }
  private static func headerNames(_ request: URLRequest) -> Set<String> {
    Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
  }
  private func authorizedRequest(url: URL, access: ImageAccess) async throws
    -> AuthorizedImageRequest
  {
    try MediaURL.validate(url)
    let authorized = try await authorization.request(url: url, access: access)
    try validateAuthorization(authorized, url: url, access: access)
    var wire = authorized.request
    wire.httpShouldHandleCookies = false
    wire.cachePolicy = .reloadIgnoringLocalCacheData
    wire.timeoutInterval = limits.timeout
    try await authorization.validate(access, credential: authorized.credential)
    return AuthorizedImageRequest(request: wire, credential: authorized.credential)
  }
  private func validateAuthorization(
    _ authorized: AuthorizedImageRequest, url: URL, access: ImageAccess
  ) throws {
    guard authorized.request.url == url, authorized.request.httpMethod == "GET",
      authorized.request.httpBody == nil, authorized.request.httpBodyStream == nil
    else { throw ImageLoadError.invalidAuthorization }
    let headers = authorized.request.allHTTPHeaderFields ?? [:]
    guard
      headers.allSatisfy({ name, value in
        !name.isEmpty && name.unicodeScalars.allSatisfy { $0.value > 32 && $0.value < 127 }
          && value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
      })
    else { throw ImageLoadError.invalidAuthorization }
    switch access {
    case .publicResource:
      let allowed = Set(["accept", "accept-language", "user-agent", "cache-control"])
      guard authorized.credential == nil,
        headers.keys.allSatisfy({ allowed.contains($0.lowercased()) })
      else { throw ImageLoadError.invalidAuthorization }
    case .account(let owner):
      guard authorized.credential?.account == owner else {
        throw ImageLoadError.invalidAuthorization
      }
    }
  }
}
