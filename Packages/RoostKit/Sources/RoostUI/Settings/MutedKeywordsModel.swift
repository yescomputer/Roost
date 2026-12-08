import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class MutedKeywordsModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var words: [MutedKeyword] = []
  public private(set) var discouraged: [String] = []
  public private(set) var receipt: MutedKeywordReceipt?
  public private(set) var retiredIDs: Set<String> = []
  public private(set) var needsReview = false
  public private(set) var recoveryReadReady = false
  public private(set) var loaded = false
  public private(set) var loading = false
  public private(set) var busy = false
  public private(set) var failed = false
  public private(set) var result: PostActionResult<[MutedKeyword]>?
  @ObservationIgnored private let source: (any MutedKeywordManaging)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var automaticRead: (id: UUID, task: Task<Void, Never>)?
  @ObservationIgnored private var observation: RequestObservation?
  public init(source: (any MutedKeywordManaging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public var available: Bool { source != nil }
  public var writable: Bool {
    !isInvalidated && loaded && !busy && !loading && !failed && !identityConflict && !needsReview
      && receipt == nil && result?.outcome != .unknown
  }
  public var identityConflict: Bool {
    guard !loading, !failed else { return false }
    guard receipt == nil || recoveryReadReady else { return false }
    return words.contains(where: { retiredIDs.contains($0.id) })
      || receipt?.hasIdentityConflict(in: words, retiredIDs: retiredIDs) == true
  }
  public var adoptionCandidate: MutedKeyword? {
    guard recoveryReadReady, !busy, !loading, !failed, !needsReview else { return nil }
    return receipt?.adoptionCandidate(in: words, retiredIDs: retiredIDs)
  }
  public var currentXCandidate: MutedKeyword? {
    guard recoveryReadReady, !busy, !loading, !failed, !needsReview else { return nil }
    return receipt?.currentXCandidate(in: words, retiredIDs: retiredIDs)
  }
  public var canResolveAbsence: Bool {
    recoveryReadReady && !busy && !loading && !failed && !identityConflict && !needsReview
      && receipt?.operation == .create
      && !words.contains(where: { $0.keyword == receipt?.intent.keyword })
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    automaticRead?.task.cancel()
    automaticRead = nil
    generation = UUID()
    words = []
    discouraged = []
    receipt = nil
    retiredIDs = []
    needsReview = false
    recoveryReadReady = false
    loaded = false
    loading = false
    busy = false
    failed = false
    result = nil
    observation = nil
  }
  public func stop() { invalidate() }
  /// Display reads survive view reconstruction; explicit reloads remain fresh.
  public func loadIfNeeded() async {
    guard !Task.isCancelled, !isInvalidated, owner != nil else { return }
    if let read = automaticRead {
      await read.task.value
      return
    }
    guard !loading, !busy, !(loaded && !failed && (receipt == nil || recoveryReadReady)) else {
      return
    }
    let id = UUID()
    let task = Task {
      guard !Task.isCancelled, !isInvalidated, automaticRead?.id == id, !loading, !busy else {
        return
      }
      await load()
    }
    automaticRead = (id, task)
    await task.value
    if automaticRead?.id == id { automaticRead = nil }
  }
  public func load() async {
    guard !isInvalidated, let owner, let source, !busy else { return }
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    // The listed words stay through a refresh and a failed one; writes wait for a read.
    recoveryReadReady = false
    defer { if generation == ticket { loading = false } }
    do {
      // Restore the local intent before the network read so an offline cold start still
      // explains the protected change. A successful read below may clear or update it.
      let saved = try await source.pending(owner: owner)
      guard generation == ticket, self.owner == owner, !Task.isCancelled else { return }
      receipt = saved
      async let readTask = source.read(owner: owner, fresh: true)
      // The suggested words are an optional hint; their failure never hides the muted list.
      async let discouragedTask = try? source.discouraged(owner: owner)
      let read = try await readTask
      let discouraged = await discouragedTask ?? []
      let pending = try await source.pending(owner: owner)
      let retired = try await source.retiredIDs(owner: owner)
      let review = try await source.needsReview(owner: owner)
      try Task.checkCancellation()
      guard generation == ticket, self.owner == owner, install(read, owner: owner) else { return }
      receipt = pending
      retiredIDs = retired
      needsReview = review
      recoveryReadReady =
        read.observation.map { pending?.recoveryFence?.precedes($0) == true } ?? false
      self.discouraged = discouraged
      loaded = true
      // A confirmation stays shown only while the fresh list still holds what X returned.
      let stillConfirmed =
        result?.outcome == .confirmed(.ack)
        && result?.value?.allSatisfy { read.value.contains($0) } == true
      if pending == nil, !stillConfirmed {
        result = nil
      }
    } catch {
      guard generation == ticket, self.owner == owner else { return }
      if error as? NotificationFilterError == .capacity { needsReview = true }
      if !Task.isCancelled { failed = true }
    }
  }
  public func change(
    _ operation: MutedKeywordOperation, intent: MutedKeywordIntent, target: MutedKeyword? = nil
  ) async {
    guard let owner, let source, writable else { return }
    let ticket = UUID()
    generation = ticket
    busy = true
    loading = false
    failed = false
    defer { if generation == ticket { busy = false } }
    let changed = await source.change(operation, intent: intent, target: target, owner: owner)
    guard generation == ticket, self.owner == owner else { return }
    result = changed
    recoveryReadReady = false
    if changed.outcome == .unknown { loaded = false }
    if case .confirmed = changed.outcome, let value = changed.value {
      apply(operation, confirmed: value, target: target)
    }
    do {
      let pending = try await source.pending(owner: owner)
      let retired = try await source.retiredIDs(owner: owner)
      let review = try await source.needsReview(owner: owner)
      guard generation == ticket, self.owner == owner else { return }
      receipt = pending
      retiredIDs = retired
      needsReview = review
    } catch {
      guard generation == ticket, self.owner == owner else { return }
      failed = true
    }
  }
  public func resolve(candidateID: String?) async {
    guard let owner, let source, receipt != nil, recoveryReadReady, !busy, !loading else { return }
    guard
      candidateID.map({ adoptionCandidate?.id == $0 || currentXCandidate?.id == $0 })
        ?? canResolveAbsence
    else { return }
    let ticket = UUID()
    generation = ticket
    busy = true
    failed = false
    defer { if generation == ticket { busy = false } }
    do {
      try await source.resolve(candidateID: candidateID, owner: owner)
      try Task.checkCancellation()
      guard generation == ticket, self.owner == owner else { return }
      let pending = try await source.pending(owner: owner)
      let retired = try await source.retiredIDs(owner: owner)
      let review = try await source.needsReview(owner: owner)
      guard generation == ticket, self.owner == owner else { return }
      receipt = pending
      retiredIDs = retired
      needsReview = review
      result = nil
      recoveryReadReady = false
    } catch {
      guard generation == ticket, self.owner == owner else { return }
      if error as? NotificationFilterError == .capacity { needsReview = true }
      if !Task.isCancelled { failed = true }
    }
  }
  /// X's response carries the written word; the list changes in place without another read.
  private func apply(
    _ operation: MutedKeywordOperation, confirmed: [MutedKeyword], target: MutedKeyword?
  ) {
    var next = words.filter { word in
      word.id != target?.id && !confirmed.contains(where: { $0.keyword == word.keyword })
    }
    if operation != .destroy {
      next.append(
        contentsOf: confirmed.map { word in
          target.map { word.preservingKnown(from: $0) } ?? word
        })
    }
    words = next
  }
  private func install(_ read: NotificationFilterRead<[MutedKeyword]>, owner: AccountRef) -> Bool {
    guard let next = read.observation, next.owner == owner else { return false }
    if let observation {
      guard next.clock == observation.clock, next.sequence > observation.sequence else {
        return false
      }
    }
    observation = next
    let previous = Dictionary(words.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
    words = read.value.map { word in
      previous[word.id].map { word.preservingKnown(from: $0) } ?? word
    }
    return true
  }
}
