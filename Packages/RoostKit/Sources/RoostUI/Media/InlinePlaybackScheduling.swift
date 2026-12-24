import CoreGraphics
import Foundation
import RoostDomain
import SwiftUI

/// Snapshot of one mounted inline video/GIF media tile evaluated by `InlinePlaybackSelector`.
nonisolated struct InlinePlaybackCandidate: Equatable, Sendable {
  let id: UUID
  /// Frame of the media tile in the list's content coordinate space.
  let frame: CGRect
  /// Optional clip rect (in the same coordinate space) imposed by a nested horizontal container
  /// such as `PostMediaCarousel`.
  let clipRect: CGRect?
  /// True when the person explicitly tapped Play on this tile while it remained visible.
  let isManual: Bool
  /// Monotonic sequence of manual requests so a newer tap deterministically supersedes an older one.
  let manualSequence: UInt64
  /// True when the person manually paused this tile or a finite video played to completion.
  let isPaused: Bool
  /// True when `InlinePlaybackPolicy` allows automatic playback for this tile's media and settings.
  let allowsAutoplay: Bool
  /// True when this tile is the active item in its carousel (always true outside a carousel).
  let isCarouselCurrent: Bool
  /// True for an animated GIF: silent and looping, it plays beside other media instead of
  /// competing for the scene's one video.
  let isLooping: Bool

  init(
    id: UUID,
    frame: CGRect,
    clipRect: CGRect? = nil,
    isManual: Bool = false,
    manualSequence: UInt64 = 0,
    isPaused: Bool = false,
    allowsAutoplay: Bool = true,
    isCarouselCurrent: Bool = true,
    isLooping: Bool = false
  ) {
    self.id = id
    self.frame = frame
    self.clipRect = clipRect
    self.isManual = isManual
    self.manualSequence = manualSequence
    self.isPaused = isPaused
    self.allowsAutoplay = allowsAutoplay
    self.isCarouselCurrent = isCarouselCurrent
    self.isLooping = isLooping
  }
}

/// Result of evaluating all registered media tiles against the current viewport.
nonisolated struct InlinePlaybackSelectionResult: Equatable, Sendable {
  /// Tile IDs meeting the visibility threshold (`>= 50%` visible; videos also carousel-current).
  let visibleIDs: Set<UUID>
  /// Selected tile to play, if any.
  let selectedID: UUID?
  /// True when `selectedID` was chosen due to an explicit manual play request.
  let isManualSelection: Bool
  /// Further visible GIFs that play beside `selectedID`.
  var loopingIDs: Set<UUID> = []
  /// Every tile that plays.
  var playingIDs: Set<UUID> { selectedID.map { loopingIDs.union([$0]) } ?? loopingIDs }
}

/// Pure UIKit-free media-block selector for inline playback.
///
/// Rules:
/// 1. Only tiles that meet the 50% visible-fraction threshold qualify; a video must also be its
///    carousel's current item, while every GIF a carousel shows qualifies.
/// 2. An active manual play request overrides automatic selection while that tile remains visible.
/// 3. Manually paused tiles (and finite videos that played to completion) are never auto-selected.
/// 4. Among autoplay-eligible visible tiles, the tile whose center is closest to the viewport's
///    vertical center wins. Ties (within 0.5 pt) break deterministically: higher (`minY` smaller),
///    then leading (`minX` smaller), then input order.
/// 5. Other autoplay-eligible visible GIFs play beside it in the same order, up to
///    `maximumPlaying` players in all.
nonisolated enum InlinePlaybackSelector {
  static let visibilityThreshold: Double = 0.5
  static let tieTolerance: CGFloat = 0.5
  /// Players at once: enough for the GIFs a carousel shows, bounded for the hardware decoders.
  static let maximumPlaying = 4

  static func visibleFraction(
    frame: CGRect,
    viewport: CGRect,
    clipRect: CGRect? = nil
  ) -> Double {
    guard frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0,
      viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0
    else { return 0 }

    let effectiveClip: CGRect
    if let clipRect {
      guard clipRect.width.isFinite, clipRect.height.isFinite, clipRect.width > 0,
        clipRect.height > 0
      else { return 0 }
      effectiveClip = viewport.intersection(clipRect)
    } else {
      effectiveClip = viewport
    }
    guard !effectiveClip.isNull, !effectiveClip.isEmpty else { return 0 }

    let overlap = frame.intersection(effectiveClip)
    guard !overlap.isNull, !overlap.isEmpty else { return 0 }

    let heightDenom = min(frame.height, viewport.height)
    let widthDenom = min(frame.width, viewport.width)
    guard heightDenom > 0, widthDenom > 0 else { return 0 }

    let vertical = min(1.0, Double(overlap.height / heightDenom))
    let horizontal = min(1.0, Double(overlap.width / widthDenom))
    return min(1.0, vertical * horizontal)
  }

  static func select(
    from candidates: [InlinePlaybackCandidate],
    viewport: CGRect
  ) -> InlinePlaybackSelectionResult {
    guard viewport.width.isFinite, viewport.height.isFinite,
      viewport.width > 0, viewport.height > 0
    else {
      return InlinePlaybackSelectionResult(
        visibleIDs: [], selectedID: nil, isManualSelection: false)
    }

    var visibleIDs: Set<UUID> = []
    var bestManual: (candidate: InlinePlaybackCandidate, index: Int)?
    var bestAuto: (candidate: InlinePlaybackCandidate, distance: CGFloat, index: Int)?
    var looping: [(candidate: InlinePlaybackCandidate, distance: CGFloat, index: Int)] = []
    let viewportCenterY = viewport.midY

    for (index, candidate) in candidates.enumerated() {
      guard candidate.isCarouselCurrent || candidate.isLooping else { continue }
      let fraction = visibleFraction(
        frame: candidate.frame, viewport: viewport, clipRect: candidate.clipRect)
      guard fraction >= visibilityThreshold else { continue }
      visibleIDs.insert(candidate.id)

      if candidate.isManual, !candidate.isPaused {
        if let current = bestManual {
          if candidate.manualSequence > current.candidate.manualSequence {
            bestManual = (candidate, index)
          }
        } else {
          bestManual = (candidate, index)
        }
        continue
      }

      guard !candidate.isPaused, candidate.allowsAutoplay else { continue }
      let distance = abs(candidate.frame.midY - viewportCenterY)
      if candidate.isLooping { looping.append((candidate, distance, index)) }
      if let current = bestAuto {
        if isPreferredAutomatic(
          candidate: candidate, distance: distance, index: index,
          over: current.candidate, currentDistance: current.distance, currentIndex: current.index)
        {
          bestAuto = (candidate, distance, index)
        }
      } else {
        bestAuto = (candidate, distance, index)
      }
    }

    let selectedID = bestManual?.candidate.id ?? bestAuto?.candidate.id
    let companions = looping.filter { $0.candidate.id != selectedID }
      .sorted {
        isPreferredAutomatic(
          candidate: $0.candidate, distance: $0.distance, index: $0.index,
          over: $1.candidate, currentDistance: $1.distance, currentIndex: $1.index)
      }
      .prefix(selectedID == nil ? maximumPlaying : maximumPlaying - 1)
    return InlinePlaybackSelectionResult(
      visibleIDs: visibleIDs,
      selectedID: selectedID,
      isManualSelection: bestManual != nil,
      loopingIDs: Set(companions.map(\.candidate.id)))
  }

  private static func isPreferredAutomatic(
    candidate: InlinePlaybackCandidate,
    distance: CGFloat,
    index: Int,
    over current: InlinePlaybackCandidate,
    currentDistance: CGFloat,
    currentIndex: Int
  ) -> Bool {
    if distance < currentDistance - tieTolerance { return true }
    if currentDistance < distance - tieTolerance { return false }
    if candidate.frame.minY < current.frame.minY - tieTolerance { return true }
    if current.frame.minY < candidate.frame.minY - tieTolerance { return false }
    if candidate.frame.minX < current.frame.minX - tieTolerance { return true }
    if current.frame.minX < candidate.frame.minX - tieTolerance { return false }
    return index < currentIndex
  }
}

/// Pure UIKit-free start-timing gate owned by the reading list controller.
///
/// Replaces each tile's independent 200 ms sleep with one unified scroll-aware decision:
/// - Manual taps and resumes of an already-live session start immediately (0 ms).
/// - Fast scrolling or flicking (`velocity > 600 pt/s`, roughly 0.7 screen heights/sec on iPhone)
///   defers automatic player allocation until scrolling slows or settles so fleeting videos never
///   allocate `AVPlayer`s.
/// - Slow reading drags (`velocity <= 600 pt/s`) or active programmatic offset steps wait one
///   unified 150 ms dwell (faster than the previous 200 ms per-tile sleep) before starting.
/// - Resting on initial open or after deceleration/drag/scroll-animation settles starts immediately.
nonisolated struct InlinePlaybackScrollGate: Equatable, Sendable {
  enum Decision: Equatable, Sendable {
    /// Start immediately without waiting (manual tap, live-session resume, or settled list).
    case startNow
    /// Slow scroll: wait one unified dwell per candidate without resetting while the same
    /// candidate remains centered.
    case dwell(Duration)
    /// Fast scroll or fast flick: defer and reset on each scroll sample until velocity drops or
    /// scrolling settles.
    case deferWhileFast(Duration)
  }

  /// Speed above which automatic player allocation is deferred (points per second).
  static let fastVelocityThreshold: CGFloat = 600
  /// Unified dwell during slow dragging or programmatic scroll motion before starting a new tile.
  static let slowScrollDwell: Duration = .milliseconds(150)
  /// Window after the last scroll sample during which idle programmatic scrolling is still
  /// considered in motion.
  static let programmaticMotionWindow: TimeInterval = 0.14

  private(set) var scrollPhase: ScrollPhase = .idle
  private(set) var velocityPointsPerSecond: CGFloat = 0
  private var awaitingInitialSettle = true
  private var lastOffsetY: CGFloat?
  private var lastSampleTime: TimeInterval?

  mutating func reset() {
    scrollPhase = .idle
    velocityPointsPerSecond = 0
    awaitingInitialSettle = true
    lastOffsetY = nil
    lastSampleTime = nil
  }

  mutating func scrollPhaseChanged(to next: ScrollPhase, now: TimeInterval) {
    scrollPhase = next
    if next == .idle {
      velocityPointsPerSecond = 0
      awaitingInitialSettle = false
      lastSampleTime = nil
    } else if next == .interacting {
      awaitingInitialSettle = false
      lastSampleTime = now
    }
  }

  mutating func didScroll(offsetY: CGFloat, now: TimeInterval) {
    guard offsetY.isFinite else { return }
    defer {
      lastOffsetY = offsetY
      lastSampleTime = now
    }
    guard let prevY = lastOffsetY, let prevTime = lastSampleTime else {
      velocityPointsPerSecond = 0
      return
    }
    let dt = max(now - prevTime, 1.0 / 120.0)
    let delta = abs(offsetY - prevY)
    if delta <= 0.5 {
      if now - prevTime >= Self.programmaticMotionWindow {
        velocityPointsPerSecond = 0
      }
      return
    }
    awaitingInitialSettle = false
    velocityPointsPerSecond = delta / CGFloat(dt)
  }

  mutating func didSettle() {
    scrollPhase = .idle
    velocityPointsPerSecond = 0
    awaitingInitialSettle = false
    lastSampleTime = nil
  }

  func decision(
    isManual: Bool,
    isResumingLiveSession: Bool,
    now: TimeInterval
  ) -> Decision {
    if isManual || isResumingLiveSession { return .startNow }

    let hasRecentMotion: Bool
    if let lastSampleTime {
      hasRecentMotion = (now - lastSampleTime) < Self.programmaticMotionWindow
    } else {
      hasRecentMotion = false
    }

    if velocityPointsPerSecond > Self.fastVelocityThreshold
      && (scrollPhase != .idle || hasRecentMotion)
    {
      return .deferWhileFast(Self.slowScrollDwell)
    }

    switch scrollPhase {
    case .decelerating, .interacting, .tracking:
      return .dwell(Self.slowScrollDwell)
    case .animating:
      return .deferWhileFast(Self.slowScrollDwell)
    case .idle:
      return (awaitingInitialSettle || hasRecentMotion) ? .dwell(Self.slowScrollDwell) : .startNow
    @unknown default:
      return (awaitingInitialSettle || hasRecentMotion) ? .dwell(Self.slowScrollDwell) : .startNow
    }
  }
}

/// Controller-owned non-`@Observable` coordinator connecting mounted `InlineMediaTile` instances
/// to `TimelineCollectionViewController` and `InlinePlaybackPool`.
///
/// Mutates only the outgoing and incoming selected tiles' per-tile state when selection changes so
/// sibling video tiles on screen do not re-evaluate.
@MainActor final class TimelineInlinePlaybackCoordinator {
  struct TileRecord {
    let id: UUID
    var itemID: TimelineListItemID?
    var allowsAutoplay: Bool
    var isCarouselCurrent: Bool
    var isLooping = false
    var isManual: Bool
    var manualSequence: UInt64
    var isPaused: Bool
    var frameProvider: @MainActor () -> (frame: CGRect, clipRect: CGRect?)?
    var hasLiveSession: @MainActor () -> Bool
    var applyVisibility: @MainActor (Bool) -> Void
    var applySelected: @MainActor (Bool) -> Void
    var applySuspended: @MainActor (Bool) -> Void
    var applyOffscreen: @MainActor () -> Void
    var clearManualState: @MainActor () -> Void
  }

  let ownerID = UUID()
  private var records: [UUID: TileRecord] = [:]
  private var insertionOrder: [UUID] = []
  private var gate = InlinePlaybackScrollGate()
  private var manualSequenceCounter: UInt64 = 0
  private var selectedID: UUID?
  /// Every tile told to play: `selectedID` and the GIFs beside it.
  private var playingIDs: Set<UUID> = []
  /// Tiles waiting for scrolling to slow down before they start.
  private var pendingDeferredIDs: Set<UUID> = []
  private var visibleIDs: Set<UUID> = []
  private(set) var isSuspended = false
  private var isPageVisible = true
  private var dwellTask: Task<Void, Never>?
  private var deferredEvaluationTask: Task<Void, Never>?

  weak var pool: InlinePlaybackPool?
  var viewportProvider: (@MainActor () -> CGRect?)?
  private let clock: @MainActor () -> TimeInterval

  init(clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
    self.clock = clock
  }

  deinit {
    dwellTask?.cancel()
    deferredEvaluationTask?.cancel()
  }

  var activeSelectedID: UUID? { selectedID }
  func isRegistered(id: UUID) -> Bool { records[id] != nil }

  func register(_ record: TileRecord) {
    if records[record.id] == nil {
      insertionOrder.append(record.id)
    }
    records[record.id] = record
    if isSuspended {
      record.applySuspended(true)
    }
    requestDeferredEvaluation()
  }

  func updateMetadata(
    id: UUID,
    itemID: TimelineListItemID?,
    allowsAutoplay: Bool,
    isCarouselCurrent: Bool,
    isLooping: Bool,
    isPaused: Bool
  ) {
    guard var record = records[id] else { return }
    let changed =
      record.itemID != itemID
      || record.allowsAutoplay != allowsAutoplay
      || record.isCarouselCurrent != isCarouselCurrent
      || record.isLooping != isLooping
      || record.isPaused != isPaused
    guard changed else { return }
    record.itemID = itemID
    record.allowsAutoplay = allowsAutoplay
    record.isCarouselCurrent = isCarouselCurrent
    record.isLooping = isLooping
    record.isPaused = isPaused
    if !isCarouselCurrent, !isLooping {
      record.isManual = false
    }
    records[id] = record
    requestDeferredEvaluation()
  }

  func unregister(id: UUID) {
    records.removeValue(forKey: id)
    insertionOrder.removeAll { $0 == id }
    if forget(id) { requestDeferredEvaluation() }
  }

  /// Drops a tile from the visible, waiting and playing sets; true when it was playing.
  @discardableResult private func forget(_ id: UUID) -> Bool {
    visibleIDs.remove(id)
    if pendingDeferredIDs.contains(id) { cancelDwell() }
    if selectedID == id {
      selectedID = nil
      pool?.setSelected(nil, owner: ownerID)
    }
    return playingIDs.remove(id) != nil
  }

  private func cancelDwell() {
    dwellTask?.cancel()
    dwellTask = nil
    pendingDeferredIDs = []
  }

  func requestManualPlay(id: UUID) {
    guard var target = records[id] else { return }
    manualSequenceCounter &+= 1
    for otherID in insertionOrder where otherID != id {
      if var other = records[otherID], other.isManual {
        other.isManual = false
        records[otherID] = other
        other.clearManualState()
      }
    }
    target.isManual = true
    target.manualSequence = manualSequenceCounter
    target.isPaused = false
    records[id] = target
    cancelDwell()
    evaluateNow(forceImmediate: true)
  }

  func tileDidPause(id: UUID) {
    guard var target = records[id] else { return }
    target.isPaused = true
    target.isManual = false
    records[id] = target
    evaluateNow(forceImmediate: false)
  }

  /// Clears coordinator tracking for a tile whose local state was reset offscreen without
  /// unregistering its anchor, so the next evaluation restores visibility and selection.
  func tileDidReset(id: UUID) {
    if var record = records[id] {
      record.isManual = false
      record.isPaused = false
      records[id] = record
    }
    forget(id)
  }

  func tileWasEvictedByPool(id: UUID) {
    guard var target = records[id] else { return }
    target.isManual = false
    records[id] = target
    if selectedID == id { selectedID = nil }
    if playingIDs.remove(id) != nil { target.applySelected(false) }
  }

  func scrollPhaseChanged(to phase: ScrollPhase) {
    let now = clock()
    gate.scrollPhaseChanged(to: phase, now: now)
    if phase == .idle {
      cancelDwell()
      evaluateNow(forceImmediate: true)
    } else {
      evaluateNow(forceImmediate: false)
    }
  }

  func didScroll(offsetY: CGFloat) {
    gate.didScroll(offsetY: offsetY, now: clock())
    // UIKit can send this from self-sizing while a prefetched cell is still dequeued.
    // Sample velocity now, but publish observable playback changes after UIKit returns.
    requestDeferredEvaluation()
  }

  func didSettleScroll() {
    gate.didSettle()
    cancelDwell()
    evaluateNow(forceImmediate: true)
  }

  func setPageVisibility(visible: Bool, playbackSuspended: Bool) {
    let wasVisible = isPageVisible
    let wasSuspended = isSuspended
    isPageVisible = visible
    isSuspended = playbackSuspended

    if !visible {
      stopAll()
      return
    }

    if playbackSuspended != wasSuspended {
      cancelDwell()
      for id in insertionOrder {
        records[id]?.applySuspended(playbackSuspended)
      }
      if !playbackSuspended {
        requestDeferredEvaluation(forceImmediate: !playingIDs.isEmpty)
      }
    } else if !wasVisible, visible {
      requestDeferredEvaluation(forceImmediate: false)
    }
  }

  func endDisplay(for itemID: TimelineListItemID) {
    var affected = false
    for id in insertionOrder {
      guard var record = records[id], record.itemID == itemID else { continue }
      affected = true
      record.isManual = false
      record.isPaused = false
      records[id] = record
      forget(id)
      record.applyOffscreen()
    }
    if affected, isPageVisible, !isSuspended {
      evaluateNow(forceImmediate: false)
    }
  }

  func stopAll() {
    cancelDwell()
    deferredEvaluationTask?.cancel()
    deferredEvaluationTask = nil
    gate.reset()
    selectedID = nil
    playingIDs.removeAll()
    visibleIDs.removeAll()
    for id in insertionOrder {
      guard var record = records[id] else { continue }
      record.isManual = false
      record.isPaused = false
      records[id] = record
      record.applyOffscreen()
    }
    pool?.clearOwner(ownerID)
  }

  func requestDeferredEvaluation(forceImmediate: Bool = false) {
    if deferredEvaluationTask != nil, !forceImmediate { return }
    deferredEvaluationTask?.cancel()
    deferredEvaluationTask = Task { @MainActor [weak self] in
      guard !Task.isCancelled, let self else { return }
      self.deferredEvaluationTask = nil
      self.evaluateNow(forceImmediate: forceImmediate)
    }
  }

  func evaluateNow(forceImmediate: Bool = false) {
    guard isPageVisible else { return }
    guard !isSuspended else { return }
    guard let viewport = viewportProvider?(), viewport.width > 0, viewport.height > 0 else {
      return
    }

    var candidates: [InlinePlaybackCandidate] = []
    candidates.reserveCapacity(insertionOrder.count)
    for id in insertionOrder {
      guard let record = records[id], let geometry = record.frameProvider() else { continue }
      candidates.append(
        InlinePlaybackCandidate(
          id: id,
          frame: geometry.frame,
          clipRect: geometry.clipRect,
          isManual: record.isManual,
          manualSequence: record.manualSequence,
          isPaused: record.isPaused,
          allowsAutoplay: record.allowsAutoplay,
          isCarouselCurrent: record.isCarouselCurrent,
          isLooping: record.isLooping))
    }

    let result = InlinePlaybackSelector.select(from: candidates, viewport: viewport)

    // 1. Immediately tear down tiles that left the 50% visible region (or lost carousel focus).
    let leftVisible = visibleIDs.subtracting(result.visibleIDs)
    for id in leftVisible {
      if var record = records[id] {
        record.isManual = false
        record.isPaused = false
        records[id] = record
        record.applyOffscreen()
      }
    }
    // Re-assert visibility for every visible tile (setters guard on equality) so a tile reset
    // independently recovers without notifying unchanged siblings.
    for id in result.visibleIDs {
      records[id]?.applyVisibility(true)
    }
    visibleIDs = result.visibleIDs

    // 2. Tiles that no longer play stop at once; one replaced by another tile keeps playing
    // until its successor may start.
    let desired = result.playingIDs
    let starting = desired.subtracting(playingIDs)
    guard !starting.isEmpty else {
      cancelDwell()
      applySelection(result.selectedID, playing: desired)
      return
    }
    applySelection(selectedID, playing: playingIDs.intersection(result.visibleIDs))

    let resumingLive = starting.allSatisfy { records[$0]?.hasLiveSession() == true }
    let decision =
      forceImmediate
      ? InlinePlaybackScrollGate.Decision.startNow
      : gate.decision(
        isManual: result.isManualSelection && result.selectedID.map(starting.contains) == true,
        isResumingLiveSession: resumingLive,
        now: clock())

    switch decision {
    case .startNow:
      cancelDwell()
      applySelection(result.selectedID, playing: desired)

    case .dwell(let delay):
      if pendingDeferredIDs == starting, dwellTask != nil {
        return
      }
      scheduleDwell(for: starting, delay: delay, settleGateOnFire: true)

    case .deferWhileFast(let delay):
      // Switching to a different candidate during fast scroll clears the outgoing selection so
      // an old video does not keep playing while a newer one waits for scrolling to slow down.
      applySelection(selectedID, playing: playingIDs.intersection(desired))
      scheduleDwell(for: starting, delay: delay, settleGateOnFire: true)
    }
  }

  private func scheduleDwell(for targetIDs: Set<UUID>, delay: Duration, settleGateOnFire: Bool) {
    dwellTask?.cancel()
    pendingDeferredIDs = targetIDs
    dwellTask = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: delay)
      } catch {
        return
      }
      guard let self, !Task.isCancelled else { return }
      self.dwellTask = nil
      self.pendingDeferredIDs = []
      if settleGateOnFire {
        self.gate.didSettle()
      }
      let allowImmediate =
        settleGateOnFire
        || self.gate.velocityPointsPerSecond <= InlinePlaybackScrollGate.fastVelocityThreshold
      self.evaluateNow(forceImmediate: allowImmediate)
    }
  }

  /// Tells only the tiles whose state changes to stop or play. A `selected` tile that does not
  /// play is no selection.
  private func applySelection(_ selected: UUID?, playing next: Set<UUID>) {
    let selected = selected.flatMap { next.contains($0) ? $0 : nil }
    let stopping = playingIDs.subtracting(next)
    selectedID = selected
    playingIDs = next
    pool?.setSelected(selected, owner: ownerID)
    for id in stopping { records[id]?.applySelected(false) }
    // Re-asserted for tiles that already play, in case one reset its local flag independently
    // (the setter guards on equality).
    for id in insertionOrder where next.contains(id) { records[id]?.applySelected(true) }
  }
}
