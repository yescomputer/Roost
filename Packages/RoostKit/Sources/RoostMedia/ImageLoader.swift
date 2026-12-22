import Foundation
import OSLog
import RoostIdentity
public import RoostNetworking
import Synchronization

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
    let transferID: UUID?
    init(_ value: DecodedImage, expiresAt: Date, varyFields: [String], transferID: UUID? = nil) {
      self.value = value
      self.expiresAt = expiresAt
      self.varyFields = varyFields
      self.transferID = transferID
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
  /// Foreground loads and prefetches of the same bytes share one transfer within the same cache
  /// epoch, so a cancelling clear never lets a post-clear load join an older in-flight transfer.
  private struct FlightKey: Hashable, Sendable {
    let url: URL
    let access: ImageAccess
    let credential: CredentialRef?
    let headers: [String]
    let cacheEpoch: UUID
    let scopeEpoch: UUID?
  }
  /// Concurrent reads of the same stable disk entry share one `cache.load` and off-actor Vary
  /// unpack flight (hits and misses alike) while keeping candidate filtering, staleness, Vary
  /// reuse checks, sizing and cancellation independent per caller.
  private struct DiskReadKey: Hashable, Sendable {
    let key: MediaByteKey
    let access: ImageAccess
    let diskGeneration: UInt64
    let cacheEpoch: UUID
    let scopeEpoch: UUID?
  }
  /// Unpacked result of one disk read flight so Vary-framed payloads copy once off-actor and are
  /// shared across concurrent waiters without retaining a separate raw-byte cache.
  private enum DiskReadResult: Sendable {
    case missing
    case entry(bytes: CachedBytes, expiresAt: Date)
    case corrupt(expiresAt: Date)
  }
  private struct WriteKey: Hashable, Sendable {
    let key: MediaByteKey
    let access: ImageAccess
    let credential: CredentialRef?
    let varyFields: [String]
    let cacheEpoch: UUID
    let scopeEpoch: UUID?
  }
  private final class SequenceGenerator: Sendable {
    private let value = Mutex<UInt64>(0)
    func next() -> UInt64 {
      value.withLock { current in
        current += 1
        return current
      }
    }
  }
  /// Tracks one cache write shared across consumers of the same HTTP transfer. Holds no response
  /// bytes or decoded images so the receipt stays reusable even after a fast write completes.
  private final class SharedCacheWrite: Sendable {
    let receipt: ImageCacheWrite
    private let expiresAt = Mutex<Date?>(nil)
    init(receipt: ImageCacheWrite) { self.receipt = receipt }
    var storedExpiresAt: Date? {
      get { expiresAt.withLock { $0 } }
      set { expiresAt.withLock { $0 = newValue } }
    }
  }
  /// Shared lifetime of one actual HTTP transfer completion across its coalesced waiters.
  private final class SharedTransfer: Sendable {
    let id = UUID()
    let sequence: UInt64
    private let writes = Mutex<[WriteKey: SharedCacheWrite]>([:])
    init(sequence: UInt64) { self.sequence = sequence }
    func write(for key: WriteKey) -> SharedCacheWrite? { writes.withLock { $0[key] } }
    func store(_ write: SharedCacheWrite, for key: WriteKey) { writes.withLock { $0[key] = write } }
  }
  private struct FetchedTransfer: Sendable {
    let response: NetworkResponse
    let shared: SharedTransfer
  }
  /// Bounded per-key ordering fence kept only while at least one load or disk read is active.
  /// `committedSequence` and `committedTransferID` ensure only the latest valid transfer mutates
  /// cache state while late consumers of that same transfer still share its write receipt and
  /// populate additional decoded sizes. `diskGeneration` advances on every cache mutation and
  /// settled disk operation so in-flight disk reads never restore stale memory, delete newer disk
  /// bytes, or coalesce with a decode of older same-length bytes.
  private struct KeyFence {
    var activeCount = 0
    var committedSequence: UInt64 = 0
    var committedTransferID: UUID?
    var diskGeneration: UInt64
  }
  private struct DiskReadMark {
    let diskGeneration: UInt64
    let hadPendingDiskOp: Bool
  }
  private struct ActiveDiskOp {
    let id: UUID
    let sequence: UInt64?
    let task: Task<Void, Never>
  }
  private enum CacheableCommit { case commit, reuseSameTransfer, superseded }
  private enum NonCacheableCommit { case commit, joinInFlight, superseded }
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
  private let reads = ReadFlightCoalescer<FlightKey, FetchedTransfer>()
  private let diskReads = ReadFlightCoalescer<DiskReadKey, DiskReadResult>()
  private let sequences = SequenceGenerator()
  private struct PendingCacheWrite: Sendable {
    let key: MediaByteKey
    let task: Task<Void, Never>
    let bytes: Int
    let image: DecodedImage
    let expiresAt: Date
    let receipt: ImageCacheWrite
    let varyFields: [String]
    let transferID: UUID
    let sharedWrite: SharedCacheWrite
  }
  private var pendingWrites: [UUID: PendingCacheWrite] = [:]
  private var latestWrites: [MediaByteKey: UUID] = [:]
  private var keyFences: [MediaByteKey: KeyFence] = [:]
  private var activeDiskOps: [MediaByteKey: ActiveDiskOp] = [:]
  private var cacheEpoch = UUID()
  private var scopeEpochs: [MediaCacheScope: UUID] = [:]
  private var pendingWriteBytes = 0
  private let prefetchGate = ImagePrefetchGate()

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
    let prefetching = request.priority == .background
    if prefetching {
      try await prefetchGate.enterPrefetch()
    } else {
      prefetchGate.enterOnScreen()
    }
    defer {
      if prefetching { prefetchGate.leavePrefetch() } else { prefetchGate.leaveOnScreen() }
    }
    // The row may have come on screen and read the picture itself during the wait.
    if prefetching, request.cachePolicy != .reload,
      let cached = try await cached(
        request, minimum: candidate.quality, allowStale: false, searchDisk: false)
    {
      return cached
    }
    let key = Self.key(request, candidate)
    beginKeyActivity(for: key)
    defer { endKeyActivity(for: key) }
    // The fetch validates the credential after its last suspension.
    let (transfer, credential, requestHeaderNames) = try await fetch(
      candidate.url, request: request, cacheEpoch: startedEpoch, scopeEpoch: startedScopeEpoch)
    let response = transfer.response
    guard response.status == 200 else { throw ImageLoadError.http(response.status) }
    let decoded = try await decodes.decode(
      response.body, maximumDimension: request.maximumDimension,
      access: request.access, credential: credential, resource: key, priority: request.priority,
      origin: .network(transfer.shared.id))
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
    if startedEpoch == cacheEpoch, startedScopeEpoch == scopeEpochs[scope] {
      if mayCache {
        let decision = cacheableCommit(transfer.shared, for: key)
        if decision != .superseded {
          if decision == .commit {
            recordCommit(
              for: key, sequence: transfer.shared.sequence, transferID: transfer.shared.id)
          }
          let maxAge = ImageCacheFreshness.maxAge(response)
          let writeKey = WriteKey(
            key: key, access: request.access, credential: credential, varyFields: varyFields,
            cacheEpoch: startedEpoch, scopeEpoch: startedScopeEpoch)
          cacheWrite = persist(
            response.body, decoded: decoded, writeKey: writeKey, transfer: transfer.shared,
            maxAge: maxAge)
        }
      } else {
        switch nonCacheableCommit(transfer.shared, for: key) {
        case .commit:
          recordCommit(for: key, sequence: transfer.shared.sequence, transferID: nil)
          forget(key)
          await removeFromDisk(
            key, owner: request.access.owner, sequence: transfer.shared.sequence)
          try await authorization.validate(request.access, credential: credential)
          try Task.checkCancellation()
        case .joinInFlight:
          if let active = activeDiskOps[key], active.sequence == transfer.shared.sequence {
            await active.task.value
            try await authorization.validate(request.access, credential: credential)
            try Task.checkCancellation()
          }
        case .superseded:
          break
        }
      }
    }
    return LoadedImage(
      decoded: decoded, candidate: candidate, source: .network, isStale: false,
      cacheWrite: cacheWrite)
  }

  @discardableResult
  private func beginKeyActivity(for key: MediaByteKey) -> UInt64 {
    if var fence = keyFences[key] {
      fence.activeCount += 1
      keyFences[key] = fence
      return fence.diskGeneration
    }
    let generation = sequences.next()
    keyFences[key] = KeyFence(activeCount: 1, diskGeneration: generation)
    return generation
  }
  private func beginDiskRead(for key: MediaByteKey) -> DiskReadMark {
    DiskReadMark(
      diskGeneration: beginKeyActivity(for: key),
      hadPendingDiskOp: latestWrites[key] != nil || activeDiskOps[key] != nil)
  }
  private func endKeyActivity(for key: MediaByteKey) {
    guard var fence = keyFences[key] else { return }
    fence.activeCount -= 1
    if fence.activeCount <= 0 {
      keyFences.removeValue(forKey: key)
    } else {
      keyFences[key] = fence
    }
  }
  private func advanceDiskGeneration(for key: MediaByteKey) {
    if var fence = keyFences[key] {
      fence.diskGeneration = sequences.next()
      keyFences[key] = fence
    }
  }
  private func recordCommit(for key: MediaByteKey, sequence: UInt64, transferID: UUID?) {
    if var fence = keyFences[key] {
      fence.committedSequence = sequence
      fence.committedTransferID = transferID
      fence.diskGeneration = sequences.next()
      keyFences[key] = fence
    }
  }
  private func cacheableCommit(_ transfer: SharedTransfer, for key: MediaByteKey)
    -> CacheableCommit
  {
    guard let fence = keyFences[key] else { return .commit }
    if transfer.sequence > fence.committedSequence { return .commit }
    if transfer.sequence == fence.committedSequence, fence.committedTransferID == transfer.id {
      return .reuseSameTransfer
    }
    return .superseded
  }
  private func nonCacheableCommit(_ transfer: SharedTransfer, for key: MediaByteKey)
    -> NonCacheableCommit
  {
    guard let fence = keyFences[key] else { return .commit }
    if transfer.sequence > fence.committedSequence { return .commit }
    if transfer.sequence == fence.committedSequence {
      return fence.committedTransferID == nil ? .joinInFlight : .commit
    }
    return .superseded
  }
  private func canApplyDiskRead(
    _ mark: DiskReadMark, for key: MediaByteKey, scope: MediaCacheScope, startedEpoch: UUID,
    startedScopeEpoch: UUID?
  ) -> Bool {
    guard startedEpoch == cacheEpoch, startedScopeEpoch == scopeEpochs[scope],
      !mark.hadPendingDiskOp, latestWrites[key] == nil, activeDiskOps[key] == nil
    else { return false }
    return keyFences[key]?.diskGeneration == mark.diskGeneration
  }
  private func removeFromDisk(
    _ key: MediaByteKey, owner: AccountRef?, sequence: UInt64? = nil
  ) async {
    let previous = activeDiskOps[key]?.task
    let id = UUID()
    let task = Task(priority: .utility) { [weak self, cache] in
      if let previous { await previous.value }
      try? await cache.remove(key, owner: owner)
      await self?.finishDiskOp(key, id: id)
    }
    activeDiskOps[key] = ActiveDiskOp(id: id, sequence: sequence, task: task)
    await task.value
  }
  private func finishDiskOp(_ key: MediaByteKey, id: UUID) {
    if activeDiskOps[key]?.id == id {
      activeDiskOps.removeValue(forKey: key)
    }
    advanceDiskGeneration(for: key)
  }

  private func persist(
    _ data: Data, decoded: DecodedImage, writeKey: WriteKey, transfer: SharedTransfer,
    maxAge: TimeInterval?
  ) -> ImageCacheWrite {
    let key = writeKey.key
    let initialExpiresAt = maxAge.map { Date().addingTimeInterval($0) } ?? .distantFuture
    if let existing = transfer.write(for: writeKey) {
      remember(
        decoded, key: key, expiresAt: existing.storedExpiresAt ?? initialExpiresAt,
        varyFields: writeKey.varyFields, transferID: transfer.id)
      return existing.receipt
    }
    if let previous = latestWrites.removeValue(forKey: key) {
      pendingWrites[previous]?.task.cancel()
    }
    evictMemory(for: key, keepingTransfer: transfer.id)
    // Memory reuse does not wait for the disk write; the stored lifetime replaces this one.
    remember(
      decoded, key: key, expiresAt: initialExpiresAt, varyFields: writeKey.varyFields,
      transferID: transfer.id)
    let id = UUID()
    let receipt = ImageCacheWrite()
    let sharedWrite = SharedCacheWrite(receipt: receipt)
    transfer.store(sharedWrite, for: writeKey)
    let encoded: Data
    do {
      encoded = try CachedBytes(data: data, varyFields: writeKey.varyFields).encoded()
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
    let access = writeKey.access
    let credential = writeKey.credential
    let varyFields = writeKey.varyFields
    let transferID = transfer.id
    let previousDiskOp = activeDiskOps[key]?.task
    let task = Task(priority: .utility) { [weak self, cache, authorization] in
      if let previousDiskOp { await previousDiskOp.value }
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
      expiresAt: initialExpiresAt, receipt: receipt, varyFields: varyFields,
      transferID: transferID, sharedWrite: sharedWrite)
    pendingWriteBytes += cost.partialValue
    latestWrites[key] = id
    activeDiskOps[key] = ActiveDiskOp(id: id, sequence: transfer.sequence, task: task)
    return receipt
  }
  private func completeWrite(
    _ key: MediaByteKey, id: UUID, image: DecodedImage? = nil, expiresAt: Date? = nil,
    varyFields: [String] = []
  ) {
    if activeDiskOps[key]?.id == id {
      activeDiskOps.removeValue(forKey: key)
    }
    guard let work = pendingWrites.removeValue(forKey: id) else { return }
    pendingWriteBytes -= work.bytes
    advanceDiskGeneration(for: key)
    guard latestWrites[key] == id else { return }
    latestWrites.removeValue(forKey: key)
    if let image, let expiresAt {
      work.sharedWrite.storedExpiresAt = expiresAt
      remember(
        image, key: key, expiresAt: expiresAt, varyFields: varyFields, transferID: work.transferID)
      for size in Array(memoryKeys[key] ?? []) where size != image.requestedMaximumDimension {
        if let box = memory.object(forKey: MemoryKey(key, size)),
          box.transferID == work.transferID
        {
          remember(
            box.value, key: key, expiresAt: expiresAt, varyFields: varyFields,
            transferID: work.transferID)
        }
      }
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
      let readMark = beginDiskRead(for: key)
      defer { endKeyActivity(for: key) }
      let result: DiskReadResult
      do {
        result = try await loadFromDisk(
          key, mark: readMark, access: request.access, scope: scope, startedEpoch: startedEpoch,
          startedScopeEpoch: startedScopeEpoch)
      } catch is CancellationError {
        throw CancellationError()
      } catch { continue }
      let bytes: CachedBytes
      let expiresAt: Date
      switch result {
      case .missing:
        continue
      case .corrupt(let entryExpiresAt):
        guard allowStale || entryExpiresAt > Date() else { continue }
        if canApplyDiskRead(
          readMark, for: key, scope: scope, startedEpoch: startedEpoch,
          startedScopeEpoch: startedScopeEpoch)
        {
          await removeFromDisk(key, owner: request.access.owner)
        }
        continue
      case .entry(let decodedBytes, let entryExpiresAt):
        guard allowStale || entryExpiresAt > Date() else { continue }
        bytes = decodedBytes
        expiresAt = entryExpiresAt
      }
      guard try await allowsVaryReuse(bytes.varyFields, url: candidate.url, access: request.access)
      else { continue }
      let decodeGeneration =
        canApplyDiskRead(
          readMark, for: key, scope: scope, startedEpoch: startedEpoch,
          startedScopeEpoch: startedScopeEpoch)
        ? readMark.diskGeneration : sequences.next()
      let decoded: DecodedImage
      do {
        decoded = try await decodes.decode(
          bytes.data, maximumDimension: request.maximumDimension,
          access: request.access, credential: nil, resource: key, priority: request.priority,
          origin: .cached(decodeGeneration))
      } catch is CancellationError { throw CancellationError() } catch {
        // Undecodable bytes are how a damaged blob is found; the index entry goes with it.
        if canApplyDiskRead(
          readMark, for: key, scope: scope, startedEpoch: startedEpoch,
          startedScopeEpoch: startedScopeEpoch)
        {
          await removeFromDisk(key, owner: request.access.owner)
        }
        continue
      }
      try await authorization.validate(request.access, credential: nil)
      try Task.checkCancellation()
      guard allowStale || expiresAt > Date() else { continue }
      if canApplyDiskRead(
        readMark, for: key, scope: scope, startedEpoch: startedEpoch,
        startedScopeEpoch: startedScopeEpoch)
      {
        remember(decoded, key: key, expiresAt: expiresAt, varyFields: bytes.varyFields)
      }
      return LoadedImage(
        decoded: decoded, candidate: candidate, source: .disk, cacheWriteFailed: false,
        isStale: expiresAt <= Date())
    }
    return nil
  }
  private func loadFromDisk(
    _ key: MediaByteKey, mark: DiskReadMark, access: ImageAccess, scope: MediaCacheScope,
    startedEpoch: UUID, startedScopeEpoch: UUID?
  ) async throws -> DiskReadResult {
    let owner = access.owner
    guard startedEpoch == cacheEpoch, startedScopeEpoch == scopeEpochs[scope],
      !mark.hadPendingDiskOp
    else {
      return try await Self.loadDiskEntry(from: cache, key: key, owner: owner)
    }
    let diskReadKey = DiskReadKey(
      key: key, access: access, diskGeneration: mark.diskGeneration,
      cacheEpoch: startedEpoch, scopeEpoch: startedScopeEpoch)
    return try await diskReads.perform(key: diskReadKey) { [cache] in
      try await Self.loadDiskEntry(from: cache, key: key, owner: owner)
    }
  }
  @concurrent private static func loadDiskEntry(
    from cache: any MediaByteCaching, key: MediaByteKey, owner: AccountRef?
  ) async throws -> DiskReadResult {
    guard let entry = try await cache.load(key, owner: owner) else { return .missing }
    try Task.checkCancellation()
    guard let bytes = try? CachedBytes.decode(entry.data) else {
      return .corrupt(expiresAt: entry.expiresAt)
    }
    return .entry(bytes: bytes, expiresAt: entry.expiresAt)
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
      let cacheWrite: ImageCacheWrite? =
        if let id = latestWrites[key], let pending = pendingWrites[id],
          let transferID = box.transferID, pending.transferID == transferID,
          !pending.task.isCancelled, [.pending, .saved].contains(pending.receipt.state)
        {
          pending.receipt
        } else {
          nil
        }
      return LoadedImage(
        decoded: box.value, candidate: candidate, source: .memory, cacheWriteFailed: false,
        isStale: box.expiresAt <= Date(), cacheWrite: cacheWrite)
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
    _ value: DecodedImage, key: MediaByteKey, expiresAt: Date, varyFields: [String],
    transferID: UUID? = nil
  ) {
    guard limits.memoryBytes > 0, value.byteCost <= limits.memoryBytes else { return }
    memory.setObject(
      Box(value, expiresAt: expiresAt, varyFields: varyFields, transferID: transferID),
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
  private func evictMemory(for key: MediaByteKey, keepingTransfer transferID: UUID) {
    guard let sizes = memoryKeys[key] else { return }
    var retained: Set<Int> = []
    for size in sizes {
      let memoryKey = MemoryKey(key, size)
      if let box = memory.object(forKey: memoryKey), box.transferID == transferID {
        retained.insert(size)
      } else {
        memory.removeObject(forKey: memoryKey)
      }
    }
    memoryKeys[key] = retained.isEmpty ? nil : retained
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
  func diskReadObservations() async -> AsyncStream<CoalescerStatistics> {
    await diskReads.observations()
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
      for key in Array(keyFences.keys) where scope == nil || key.scope == scope {
        keyFences[key]?.committedTransferID = nil
        keyFences[key]?.diskGeneration = sequences.next()
      }
      let writes = pendingWrites.values.filter { scope == nil || $0.key.scope == scope }.map(\.task)
      for task in writes { task.cancel() }
      let diskOps = activeDiskOps.filter { scope == nil || $0.key.scope == scope }.map(\.value.task)
      for key in Set(memoryKeys.keys).union(latestWrites.keys)
      where scope == nil || key.scope == scope {
        forget(key)
      }
      await decodes.invalidate(scope: scope)
      for task in writes { await task.value }
      for task in diskOps { await task.value }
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

  private func fetch(
    _ initial: URL, request: ImageRequest, cacheEpoch: UUID, scopeEpoch: UUID?
  ) async throws -> (
    FetchedTransfer, CredentialRef?, Set<String>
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
          .sorted(),
        cacheEpoch: cacheEpoch, scopeEpoch: scopeEpoch)
      let transfer = try await reads.perform(key: key) { [transport, limits, wire, sequences] in
        let started = Date()
        let sequence = sequences.next()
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
        let normalized = NetworkResponse(
          url: response.url, status: response.status, headers: response.headers,
          body: response.body, timings: response.timings,
          requestStartedAt: response.requestStartedAt ?? started,
          responseReceivedAt: response.responseReceivedAt ?? Date())
        return FetchedTransfer(response: normalized, shared: SharedTransfer(sequence: sequence))
      }
      let response = transfer.response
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
        return (transfer, authorized.credential, initialHeaderNames.union(Self.headerNames(wire)))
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
