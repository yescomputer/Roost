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
/// Network bytes join only network decodes, which come from the same coalesced transfer, so
/// newly fetched bytes never take the decode of an older cached copy.
/// Cancelled native work keeps its slot until the decoder returns, since ImageIO cannot be
/// interrupted in the middle of thumbnail creation.
actor ImageDecodeCoordinator {
  private struct Key: Hashable, Sendable {
    let byteCount: Int
    let fromNetwork: Bool
    let dimension: Int
    let access: ImageAccess
    let credential: CredentialRef?
    let resource: MediaByteKey
  }
  private struct Consumer {
    let continuation: CheckedContinuation<DecodedImage, any Error>
    let priority: NetworkPriority
  }
  private struct Job {
    let key: Key
    let data: Data
    var consumers: [UUID: Consumer]
    var task: Task<Void, Never>?
  }
  private let decoder: any ImageDecoding
  private let limits: ImageLimits
  private var jobs: [UUID: Job] = [:]
  private var shared: [Key: UUID] = [:]
  private var queue: [UUID] = []
  private var running = 0
  private var observers: [UUID: AsyncStream<ImageDecodeStatistics>.Continuation] = [:]

  init(decoder: any ImageDecoding, limits: ImageLimits) {
    self.decoder = decoder
    self.limits = limits
  }

  func decode(
    _ data: Data, maximumDimension: Int, access: ImageAccess, credential: CredentialRef?,
    resource: MediaByteKey, priority: NetworkPriority, fromNetwork: Bool = false
  ) async throws -> DecodedImage {
    try Task.checkCancellation()
    guard data.count <= limits.maximumEncodedBytes else { throw ImageLoadError.oversizedImage }
    let key = Key(
      byteCount: data.count, fromNetwork: fromNetwork, dimension: maximumDimension,
      access: access, credential: credential, resource: resource)
    let consumer = UUID()
    let image: DecodedImage = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          return
        }
        let waiting = Consumer(continuation: continuation, priority: priority)
        if let id = shared[key], jobs[id] != nil {
          jobs[id]?.consumers[consumer] = waiting
        } else {
          let id = UUID()
          jobs[id] = Job(key: key, data: data, consumers: [consumer: waiting])
          shared[key] = id
          queue.append(id)
        }
        startQueued()
        publish()
      }
    } onCancel: {
      Task { await self.cancel(consumer) }
    }
    try Task.checkCancellation()
    return image
  }

  func invalidate(scope: MediaCacheScope?) {
    for id in Array(jobs.keys) {
      guard let job = jobs[id], scope == nil || Self.scope(job.key.access) == scope else {
        continue
      }
      for consumer in job.consumers.values {
        consumer.continuation.resume(throwing: CancellationError())
      }
      jobs[id]?.consumers = [:]
      abandon(id)
    }
    startQueued()
    publish()
  }

  private static func scope(_ access: ImageAccess) -> MediaCacheScope {
    access.owner.map { .account($0.id) } ?? .publicResource
  }

  private func cancel(_ consumer: UUID) {
    guard let id = jobs.first(where: { $0.value.consumers[consumer] != nil })?.key,
      let waiting = jobs[id]?.consumers.removeValue(forKey: consumer)
    else { return }
    waiting.continuation.resume(throwing: CancellationError())
    if jobs[id]?.consumers.isEmpty == true { abandon(id) }
    startQueued()
    publish()
  }

  private func abandon(_ id: UUID) {
    guard let job = jobs[id] else { return }
    if shared[job.key] == id { shared.removeValue(forKey: job.key) }
    if let task = job.task {
      task.cancel()
    } else {
      jobs.removeValue(forKey: id)
      queue.removeAll { $0 == id }
    }
  }

  private func startQueued() {
    while running < 2, !queue.isEmpty {
      var first = 0
      for index in queue.indices where priority(of: queue[index]) > priority(of: queue[first]) {
        first = index
      }
      let id = queue.remove(at: first)
      guard let job = jobs[id], !job.consumers.isEmpty else { continue }
      running += 1
      let data = job.data
      let dimension = job.key.dimension
      let taskPriority: TaskPriority =
        switch priority(of: id) {
        case 2: .userInitiated
        case 1: .medium
        default: .utility
        }
      jobs[id]?.task = Task.detached(priority: taskPriority) { [decoder, limits, weak self] in
        let result: Result<DecodedImage, any Error>
        do {
          try Task.checkCancellation()
          let image = try await decoder.decode(
            data, maximumDimension: dimension, limits: limits)
          try Task.checkCancellation()
          result = .success(image)
        } catch { result = .failure(error) }
        await self?.finish(id, result: result)
      }
    }
  }

  private func priority(of id: UUID) -> Int {
    jobs[id]?.consumers.values.map {
      switch $0.priority {
      case .background: 0
      case .normal: 1
      case .interactive: 2
      }
    }.max() ?? -1
  }

  private func finish(_ id: UUID, result: Result<DecodedImage, any Error>) {
    guard let job = jobs.removeValue(forKey: id) else { return }
    running -= 1
    if shared[job.key] == id { shared.removeValue(forKey: job.key) }
    for consumer in job.consumers.values { consumer.continuation.resume(with: result) }
    startQueued()
    publish()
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
      running: running, queued: queue.count,
      consumers: jobs.values.reduce(0) { $0 + $1.consumers.count })
  }
  private func publish() { for observer in observers.values { observer.yield(statistics) } }
  private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
}
