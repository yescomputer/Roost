import Foundation
import RoostIdentity
import RoostNetworking

struct ImageDecodeStatistics: Sendable, Equatable {
  let running: Int
  let queued: Int
  let consumers: Int
}

/// Shares one cache variant's decode between concurrent consumers without hashing the payload:
/// the resource variant, its byte count, the size, the owner and the bytes' origin identify it.
/// Network bytes join only decodes from the same transfer identity, and cached bytes join only
/// decodes from the same disk generation, so newly fetched or rewritten bytes never take the
/// decode of an older cached copy or another same-length response.
/// Cancelled native work keeps its slot until the decoder returns, since ImageIO cannot be
/// interrupted in the middle of thumbnail creation.
actor ImageDecodeCoordinator {
  enum Origin: Hashable, Sendable {
    case cached(UInt64)
    case network(UUID)
  }

  private struct Key: Hashable, Sendable {
    let byteCount: Int
    let origin: Origin
    let dimension: Int
    let access: ImageAccess
    let credential: CredentialRef?
    let resource: MediaByteKey
  }

  private struct Consumer {
    let continuation: CheckedContinuation<DecodedImage, any Error>
    let priority: NetworkPriority
  }

  // Only the coordinator touches a job. Positions in the heap change, but its original
  // consumer ID remains the FIFO tie-breaker through priority changes and cancellations.
  private final class Job {
    let id: UInt64
    let key: Key
    let data: Data
    private(set) var consumers: [UInt64: Consumer] = [:]
    private var interactive = 0
    private var normal = 0
    var queueIndex: Int?
    var task: Task<Void, Never>?

    init(id: UInt64, key: Key, data: Data) {
      self.id = id
      self.key = key
      self.data = data
    }

    var priority: TaskPriority {
      if interactive > 0 { return .userInitiated }
      if normal > 0 { return .medium }
      return .utility
    }

    func addConsumer(_ id: UInt64, _ consumer: Consumer) {
      consumers[id] = consumer
      updatePriority(consumer.priority, by: 1)
    }

    func removeConsumer(_ id: UInt64) -> Consumer? {
      guard let removed = consumers.removeValue(forKey: id) else { return nil }
      updatePriority(removed.priority, by: -1)
      return removed
    }

    private func updatePriority(_ priority: NetworkPriority, by delta: Int) {
      switch priority {
      case .interactive: interactive += delta
      case .normal: normal += delta
      case .background: break
      }
    }
  }

  private static let idleRetentionLimit = 32

  private let decoder: any ImageDecoding
  private let limits: ImageLimits
  private var shared: [Key: Job] = [:]
  private var queuedHeap: [Job] = []
  private var nextConsumerID: UInt64 = 0
  private var running = 0
  private var consumerCount = 0
  private var observers: [UUID: AsyncStream<ImageDecodeStatistics>.Continuation] = [:]

  init(decoder: any ImageDecoding, limits: ImageLimits) {
    self.decoder = decoder
    self.limits = limits
  }

  func decode(
    _ data: Data, maximumDimension: Int, access: ImageAccess, credential: CredentialRef?,
    resource: MediaByteKey, priority: NetworkPriority, origin: Origin
  ) async throws -> DecodedImage {
    try Task.checkCancellation()
    guard data.count <= limits.maximumEncodedBytes else { throw ImageLoadError.oversizedImage }
    let key = Key(
      byteCount: data.count, origin: origin, dimension: maximumDimension,
      access: access, credential: credential, resource: resource)
    nextConsumerID += 1
    let consumer = nextConsumerID
    let image: DecodedImage = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          return
        }
        let waiting = Consumer(continuation: continuation, priority: priority)
        consumerCount += 1
        if let job = shared[key] {
          let previous = job.priority
          job.addConsumer(consumer, waiting)
          reprioritizeQueued(job, from: previous)
        } else {
          let job = Job(id: consumer, key: key, data: data)
          job.addConsumer(consumer, waiting)
          shared[key] = job
          enqueue(job)
        }
        startQueued()
        publish()
      }
    } onCancel: {
      Task { await self.cancel(consumer, for: key) }
    }
    try Task.checkCancellation()
    return image
  }

  func invalidate(scope: MediaCacheScope?) {
    let cancelled: Result<DecodedImage, any Error> = .failure(CancellationError())
    if let scope {
      let affected = shared.values.filter { Self.scope($0.key.access) == scope }
      guard !affected.isEmpty else { return }
      for job in affected {
        shared.removeValue(forKey: job.key)
        job.task?.cancel()
        job.queueIndex = nil
        finishConsumers(of: job, with: cancelled)
      }
      compactAndHeapifyQueue()
    } else {
      for job in shared.values {
        job.task?.cancel()
        finishConsumers(of: job, with: cancelled)
      }
      shared.removeAll(keepingCapacity: true)
      queuedHeap.removeAll(keepingCapacity: true)
    }
    trimIdleStorage()
    publish()
  }

  private static func scope(_ access: ImageAccess) -> MediaCacheScope {
    access.owner.map { .account($0.id) } ?? .publicResource
  }

  private func cancel(_ consumer: UInt64, for key: Key) {
    guard let job = shared[key] else { return }
    let previous = job.priority
    guard let waiting = job.removeConsumer(consumer) else { return }
    consumerCount -= 1
    waiting.continuation.resume(throwing: CancellationError())
    if job.consumers.isEmpty {
      shared.removeValue(forKey: key)
      job.task?.cancel()
      removeQueued(job)
    } else {
      reprioritizeQueued(job, from: previous)
    }
    trimIdleStorage()
    publish()
  }

  private func startQueued() {
    while running < 2, let job = queuedHeap.first {
      removeQueued(job)
      running += 1
      let key = job.key
      let id = job.id
      let data = job.data
      let dimension = job.key.dimension
      let taskPriority = job.priority
      job.task = Task.detached(priority: taskPriority) { [decoder, limits, weak self] in
        let result: Result<DecodedImage, any Error>
        do {
          try Task.checkCancellation()
          let image = try await decoder.decode(
            data, maximumDimension: dimension, limits: limits)
          try Task.checkCancellation()
          result = .success(image)
        } catch { result = .failure(error) }
        await self?.finish(id, for: key, result: result)
      }
    }
  }

  private func finish(_ id: UInt64, for key: Key, result: Result<DecodedImage, any Error>) {
    running -= 1
    // An abandoned decode still occupied a real slot. Never satisfy a newer job for its key.
    if let job = shared[key], job.id == id {
      shared.removeValue(forKey: key)
      finishConsumers(of: job, with: result)
    }
    startQueued()
    trimIdleStorage()
    publish()
  }

  private func finishConsumers(of job: Job, with result: Result<DecodedImage, any Error>) {
    consumerCount -= job.consumers.count
    for consumer in job.consumers.values { consumer.continuation.resume(with: result) }
  }

  private func isHigherPriority(_ lhs: Job, than rhs: Job) -> Bool {
    if lhs.priority != rhs.priority {
      return lhs.priority > rhs.priority
    }
    return lhs.id < rhs.id
  }

  private func enqueue(_ job: Job) {
    let index = queuedHeap.count
    job.queueIndex = index
    queuedHeap.append(job)
    siftUp(from: index)
  }

  private func removeQueued(_ job: Job) {
    guard let index = job.queueIndex else { return }
    job.queueIndex = nil
    let lastIndex = queuedHeap.count - 1
    if index == lastIndex {
      queuedHeap.removeLast()
      return
    }
    let replacement = queuedHeap.removeLast()
    queuedHeap[index] = replacement
    replacement.queueIndex = index
    if index > 0, isHigherPriority(replacement, than: queuedHeap[(index - 1) / 2]) {
      siftUp(from: index)
    } else {
      siftDown(from: index)
    }
  }

  private func reprioritizeQueued(_ job: Job, from previous: TaskPriority) {
    guard let index = job.queueIndex, job.priority != previous else { return }
    if job.priority > previous {
      siftUp(from: index)
    } else {
      siftDown(from: index)
    }
  }

  private func compactAndHeapifyQueue() {
    queuedHeap.removeAll { $0.queueIndex == nil }
    for i in queuedHeap.indices { queuedHeap[i].queueIndex = i }
    for i in (0..<(queuedHeap.count / 2)).reversed() { siftDown(from: i) }
  }

  private func siftUp(from startIndex: Int) {
    var child = startIndex
    while child > 0 {
      let parent = (child - 1) / 2
      guard isHigherPriority(queuedHeap[child], than: queuedHeap[parent]) else { break }
      queuedHeap.swapAt(child, parent)
      queuedHeap[child].queueIndex = child
      queuedHeap[parent].queueIndex = parent
      child = parent
    }
  }

  private func siftDown(from startIndex: Int) {
    var parent = startIndex
    let count = queuedHeap.count
    while true {
      let left = parent * 2 + 1
      guard left < count else { break }
      var best = left
      let right = left + 1
      if right < count, isHigherPriority(queuedHeap[right], than: queuedHeap[left]) {
        best = right
      }
      guard isHigherPriority(queuedHeap[best], than: queuedHeap[parent]) else { break }
      queuedHeap.swapAt(parent, best)
      queuedHeap[parent].queueIndex = parent
      queuedHeap[best].queueIndex = best
      parent = best
    }
  }

  private func trimIdleStorage() {
    if queuedHeap.isEmpty, queuedHeap.capacity > Self.idleRetentionLimit {
      queuedHeap.removeAll(keepingCapacity: false)
    }
    if shared.isEmpty, shared.capacity > Self.idleRetentionLimit {
      shared.removeAll(keepingCapacity: false)
    }
  }

  func observations() -> AsyncStream<ImageDecodeStatistics> {
    let id = UUID()
    let pair = AsyncStream<ImageDecodeStatistics>.makeStream(bufferingPolicy: .bufferingNewest(1))
    observers[id] = pair.continuation
    pair.continuation.yield(statistics)
    pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
    return pair.stream
  }

  private var statistics: ImageDecodeStatistics {
    ImageDecodeStatistics(
      running: running, queued: queuedHeap.count, consumers: consumerCount)
  }

  private func publish() {
    guard !observers.isEmpty else { return }
    let current = statistics
    for observer in observers.values { observer.yield(current) }
  }

  private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
}
