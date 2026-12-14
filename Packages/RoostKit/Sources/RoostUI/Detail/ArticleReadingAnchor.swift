import CoreGraphics
import Foundation
import RoostDomain
public import RoostIdentity
import SwiftUI

/// Identifies one rendered block inside a specific article occurrence and account session.
nonisolated struct ArticleBlockKey: Hashable, Sendable {
  let scope: ArticleScrollScope
  let articleID: String
  let blockID: String
}

/// Captures the reader's current paragraph position within an expanded Article.
nonisolated struct ArticleParagraphAnchor: Equatable, Sendable {
  let scope: ArticleScrollScope
  let articleID: String
  let blockID: String
  /// `normalizedScrollOffset - blockFrame.minY` when captured.
  let offsetInBlock: CGFloat
  /// Clamped 0...1 fraction scrolled through `blockFrame.height` when `offsetInBlock >= 0`.
  let fractionInBlock: CGFloat
  /// The block's frame at capture time, used to detect when SwiftUI has reflowed this block.
  let capturedBlockFrame: CGRect

  init(
    scope: ArticleScrollScope, articleID: String, blockID: String, offsetInBlock: CGFloat,
    fractionInBlock: CGFloat, capturedBlockFrame: CGRect = .zero
  ) {
    self.scope = scope
    self.articleID = articleID
    self.blockID = blockID
    self.offsetInBlock = offsetInBlock
    self.fractionInBlock = fractionInBlock
    self.capturedBlockFrame = capturedBlockFrame
  }

  var key: ArticleBlockKey {
    ArticleBlockKey(scope: scope, articleID: articleID, blockID: blockID)
  }

  var scrollAnchor: ArticleScrollAnchor {
    ArticleScrollAnchor(scope: scope, target: .block(article: articleID, block: blockID))
  }

  /// Target normalized scroll offset to keep this paragraph at the same reading point after
  /// typography, container size, or navigation changes.
  func targetScrollOffset(for blockFrame: CGRect) -> Double {
    if offsetInBlock >= 0 {
      return Double(blockFrame.minY + fractionInBlock * max(0, blockFrame.height))
    }
    return Double(max(0, blockFrame.minY + offsetInBlock))
  }
}

/// Layout inputs that change how an Article wraps and flows vertically.
nonisolated struct ArticleLayoutSignature: Equatable, Sendable {
  let detailSize: CGFloat
  let lineHeight: ReadingLineHeight
  let dynamicType: DynamicTypeSize
  let containerWidth: CGFloat
  let containerHeight: CGFloat

  func differsMeaningfully(from other: Self) -> Bool {
    detailSize != other.detailSize
      || lineHeight != other.lineHeight
      || dynamicType != other.dynamicType
      || abs(containerWidth - other.containerWidth) > 0.5
      || abs(containerHeight - other.containerHeight) > 0.5
  }

  func causesTextReflow(relativeTo other: Self) -> Bool {
    detailSize != other.detailSize
      || lineHeight != other.lineHeight
      || dynamicType != other.dynamicType
      || abs(containerWidth - other.containerWidth) > 0.5
  }
}

/// Account- and query-scoped memory of the most recent mid-article paragraph anchor so returning
/// from an embedded post restores the exact paragraph even if SwiftUI recreates the detail page.
@MainActor
public final class ArticleReadingPositionStore {
  private struct SessionKey: Hashable {
    let owner: AccountRef
    let query: QueryIdentity
  }
  private var anchors: [SessionKey: ArticleParagraphAnchor] = [:]
  private let recordsLiveFrames: Bool
  private var liveFrames: [SessionKey: [String: CGRect]] = [:]

  public init() {
    self.recordsLiveFrames = false
  }

  init(recordsLiveFrames: Bool) {
    self.recordsLiveFrames = recordsLiveFrames
  }

  func save(_ anchor: ArticleParagraphAnchor, for owner: AccountRef, query: QueryIdentity) {
    guard anchor.scope.owner == owner else { return }
    anchors[SessionKey(owner: owner, query: query)] = anchor
  }

  func anchor(for owner: AccountRef, query: QueryIdentity) -> ArticleParagraphAnchor? {
    guard let saved = anchors[SessionKey(owner: owner, query: query)],
      saved.scope.owner == owner
    else { return nil }
    return saved
  }

  func recordLiveFrame(
    _ frame: CGRect, blockID: String, for owner: AccountRef, query: QueryIdentity
  ) {
    guard recordsLiveFrames, frame.height > 0, frame.minY.isFinite else { return }
    liveFrames[SessionKey(owner: owner, query: query), default: [:]][blockID] = frame
  }

  func liveBlockFrame(_ blockID: String, for owner: AccountRef, query: QueryIdentity) -> CGRect? {
    liveFrames[SessionKey(owner: owner, query: query)]?[blockID]
  }

  func clear(for owner: AccountRef, query: QueryIdentity) {
    let key = SessionKey(owner: owner, query: query)
    anchors.removeValue(forKey: key)
    if !liveFrames.isEmpty {
      liveFrames.removeValue(forKey: key)
    }
  }

  public func retain(_ activeOwners: Set<AccountRef>) {
    anchors = anchors.filter { activeOwners.contains($0.key.owner) }
    if !liveFrames.isEmpty {
      liveFrames = liveFrames.filter { activeOwners.contains($0.key.owner) }
    }
  }

  public func clear() {
    anchors.removeAll()
    liveFrames.removeAll()
  }
}

/// Pure, non-observable state machine tracking expanded Article paragraph geometry and bounded
/// scroll restoration across typography changes, viewport resizes/rotations, and push/pop returns.
@MainActor
final class ArticleReadingPositionTracker {
  enum RestoreAction: Equatable {
    case none
    case wait
    case scrollToY(Double)
    case scrollToID(ArticleScrollAnchor)
    case reached
    case stop
  }

  private struct AccountScope: Equatable {
    let account: AccountRef
  }

  /// Lazily built spatial index of measured blocks sorted by `minY` with a monotonic prefix
  /// maximum of `maxY`, allowing `O(log n)` lookup of the topmost block crossing any reading line.
  private nonisolated struct BlockIndex {
    nonisolated struct Entry {
      let key: ArticleBlockKey
      let frame: CGRect
      var prefixMaxY: CGFloat
    }

    private(set) var entries: [Entry] = []
    private(set) var rebuildCount = 0
    private var isDirty = false

    mutating func markDirty() {
      isDirty = true
    }

    mutating func reset() {
      entries.removeAll()
      isDirty = false
    }

    mutating func rebuildIfNeeded(from blocks: [ArticleBlockKey: CGRect]) {
      guard isDirty else { return }
      entries.removeAll(keepingCapacity: true)
      entries.reserveCapacity(blocks.count)
      for (key, frame) in blocks {
        entries.append(Entry(key: key, frame: frame, prefixMaxY: frame.maxY))
      }
      entries.sort(by: Self.areInOrder)
      var runningMaxY = -CGFloat.infinity
      for index in entries.indices {
        runningMaxY = max(runningMaxY, entries[index].frame.maxY)
        entries[index].prefixMaxY = runningMaxY
      }
      isDirty = false
      rebuildCount += 1
    }

    func anchor(normalizedScrollOffset: CGFloat, visibleHeight: CGFloat) -> ArticleParagraphAnchor?
    {
      guard !entries.isEmpty else { return nil }
      let readingLine = normalizedScrollOffset + 8
      let top = entries[0].frame.minY
      let bottom = entries[entries.count - 1].prefixMaxY
      // If the reader scrolled past the entire article (e.g. into replies), stop holding an
      // article paragraph anchor so changing font size in replies doesn't jump back up.
      // If the article hasn't reached the upper reading area yet, keep anchor nil.
      guard bottom > readingLine, top <= normalizedScrollOffset + visibleHeight * 0.5 else {
        return nil
      }
      var low = 0
      var high = entries.count - 1
      while low < high {
        let mid = low + (high - low) / 2
        if entries[mid].prefixMaxY > readingLine {
          high = mid
        } else {
          low = mid + 1
        }
      }
      var chosen = entries[low]
      let minY = chosen.frame.minY
      var index = low + 1
      while index < entries.count, entries[index].frame.minY - minY <= 0.5 {
        let candidate = entries[index]
        if candidate.frame.maxY > readingLine, candidate.key.blockID < chosen.key.blockID {
          chosen = candidate
        }
        index += 1
      }
      let offsetInBlock = normalizedScrollOffset - chosen.frame.minY
      let fractionInBlock: CGFloat =
        offsetInBlock >= 0 ? min(1, max(0, offsetInBlock / max(1, chosen.frame.height))) : 0
      return ArticleParagraphAnchor(
        scope: chosen.key.scope, articleID: chosen.key.articleID, blockID: chosen.key.blockID,
        offsetInBlock: offsetInBlock, fractionInBlock: fractionInBlock,
        capturedBlockFrame: chosen.frame)
    }

    private static func areInOrder(_ lhs: Entry, _ rhs: Entry) -> Bool {
      if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY < rhs.frame.minY }
      if lhs.key.blockID != rhs.key.blockID { return lhs.key.blockID < rhs.key.blockID }
      if lhs.key.articleID != rhs.key.articleID { return lhs.key.articleID < rhs.key.articleID }
      return scopeLessThan(lhs.key.scope, rhs.key.scope)
    }

    private static func scopeLessThan(_ lhs: ArticleScrollScope, _ rhs: ArticleScrollScope) -> Bool
    {
      if lhs.owner.id.userID != rhs.owner.id.userID {
        return lhs.owner.id.userID < rhs.owner.id.userID
      }
      if lhs.owner.sessionGeneration != rhs.owner.sessionGeneration {
        return lhs.owner.sessionGeneration < rhs.owner.sessionGeneration
      }
      let lhsPost = lhs.post?.postID ?? ""
      let rhsPost = rhs.post?.postID ?? ""
      if lhsPost != rhsPost { return lhsPost < rhsPost }
      let lhsEntry = lhs.entry?.entryID ?? ""
      let rhsEntry = rhs.entry?.entryID ?? ""
      if lhsEntry != rhsEntry { return lhsEntry < rhsEntry }
      return (lhs.child ?? "") < (rhs.child ?? "")
    }
  }

  private var scope: AccountScope?
  private(set) var blocks: [ArticleBlockKey: CGRect] = [:]
  private var blockIndex = BlockIndex()
  private var storedActiveAnchor: ArticleParagraphAnchor?
  private var pendingAnchorViewport: (offset: CGFloat, visibleHeight: CGFloat)?
  private(set) var pendingRestore: ArticleParagraphAnchor?
  private(set) var layoutSignature: ArticleLayoutSignature?
  private var savedReturnAnchor: ArticleParagraphAnchor?
  private var preChangeFrame: CGRect?
  private var preChangeContentHeight: CGFloat?
  private var blocksAwaitingWidthCatchup: Set<ArticleBlockKey> = []
  private var awaitingReflow = false
  private var requestedIDRecovery = false
  private(set) var moves = ScrollCorrectionMoves()

  var trackedAccount: AccountRef? { scope?.account }
  var indexRebuildCount: Int { blockIndex.rebuildCount }
  var activeAnchor: ArticleParagraphAnchor? {
    resolveActiveAnchorIfNeeded()
    return storedActiveAnchor
  }

  func configure(owner: AccountRef) {
    if scope?.account != owner {
      reset()
      scope = AccountScope(account: owner)
    }
  }

  func reset() {
    blocks.removeAll()
    blockIndex.reset()
    storedActiveAnchor = nil
    pendingAnchorViewport = nil
    pendingRestore = nil
    savedReturnAnchor = nil
    layoutSignature = nil
    preChangeFrame = nil
    preChangeContentHeight = nil
    blocksAwaitingWidthCatchup.removeAll()
    awaitingReflow = false
    requestedIDRecovery = false
    moves.reset()
  }

  /// Updates only the cached frame while the page is covered in a navigation stack, leaving
  /// the saved anchor and previous layout signature intact until the page reappears.
  func recordCoveredBlockFrame(
    scope: ArticleScrollScope, articleID: String, blockID: String, frame: CGRect
  ) {
    guard trackedAccount == nil || scope.owner == trackedAccount, frame.height > 0,
      frame.minY.isFinite
    else { return }
    let key = ArticleBlockKey(scope: scope, articleID: articleID, blockID: blockID)
    guard blocks[key] != frame else { return }
    resolveActiveAnchorIfNeeded()
    blocks[key] = frame
    blockIndex.markDirty()
  }

  /// Records a block's current frame in the scroll content coordinate space.
  func recordBlock(
    scope: ArticleScrollScope, articleID: String, blockID: String, frame: CGRect,
    normalizedScrollOffset: CGFloat, visibleHeight: CGFloat,
    layout: ArticleLayoutSignature? = nil, scrollContentHeight: CGFloat? = nil
  ) {
    guard trackedAccount == nil || scope.owner == trackedAccount, frame.height > 0,
      frame.minY.isFinite
    else {
      return
    }
    if let layout {
      _ = observeLayout(layout, scrollContentHeight: scrollContentHeight)
    }
    let key = ArticleBlockKey(scope: scope, articleID: articleID, blockID: blockID)
    let existing = blocks[key]
    let wasAwaitingWidthCatchup = blocksAwaitingWidthCatchup.remove(key) != nil
    // If SwiftUI delivers a resized block frame before container width updates, latch the previous
    // paragraph anchor before overwriting block frames. Ignore sibling blocks catching up to a
    // width change that has already been latched or restored.
    if pendingRestore == nil, !wasAwaitingWidthCatchup, let existing, existing.width > 0,
      frame.width > 0, abs(existing.width - frame.width) > 0.5, let anchor = activeAnchor
    {
      latchPendingRestore(
        anchor, awaitingReflow: true, scrollContentHeight: scrollContentHeight)
      blocksAwaitingWidthCatchup.remove(key)
    }
    if pendingRestore == nil, normalizedScrollOffset > 2, visibleHeight <= 0, existing != frame {
      resolveActiveAnchorIfNeeded()
    }
    if existing != frame {
      blocks[key] = frame
      blockIndex.markDirty()
    }
    if let pending = pendingRestore {
      if key == pending.key, awaitingReflow {
        if let previous = preChangeFrame, previous.height > 0 {
          if abs(frame.minY - previous.minY) > 0.5 || abs(frame.height - previous.height) > 0.5
            || abs(frame.width - previous.width) > 0.5
          {
            awaitingReflow = false
          }
        } else {
          awaitingReflow = false
        }
      }
      return
    }
    scheduleActiveAnchorUpdate(
      normalizedScrollOffset: normalizedScrollOffset, visibleHeight: visibleHeight)
  }

  /// Updates the active paragraph anchor while the reader scrolls normally.
  func observeScroll(normalizedScrollOffset: CGFloat, visibleHeight: CGFloat) {
    moves.reported()
    guard pendingRestore == nil else { return }
    scheduleActiveAnchorUpdate(
      normalizedScrollOffset: normalizedScrollOffset, visibleHeight: visibleHeight)
  }

  /// Latches the current paragraph anchor when typography or viewport size changes.
  @discardableResult
  func observeLayout(_ next: ArticleLayoutSignature, scrollContentHeight: CGFloat?) -> Bool {
    guard let previous = layoutSignature else {
      layoutSignature = next
      return false
    }
    guard next.differsMeaningfully(from: previous) else { return false }
    layoutSignature = next
    guard let anchor = pendingRestore ?? activeAnchor else { return false }
    let needsReflow = next.causesTextReflow(relativeTo: previous)
    latchPendingRestore(
      anchor, awaitingReflow: needsReflow, scrollContentHeight: scrollContentHeight)
    return true
  }

  private func latchPendingRestore(
    _ anchor: ArticleParagraphAnchor, awaitingReflow needsReflow: Bool,
    scrollContentHeight: CGFloat?
  ) {
    resolveActiveAnchorIfNeeded()
    let baselineFrame =
      anchor.capturedBlockFrame.height > 0 ? anchor.capturedBlockFrame : blocks[anchor.key]
    pendingRestore = anchor
    preChangeFrame = baselineFrame
    preChangeContentHeight = scrollContentHeight
    if needsReflow {
      blocksAwaitingWidthCatchup = Set(blocks.keys)
    }
    if needsReflow, let baselineFrame, let current = blocks[anchor.key],
      abs(current.minY - baselineFrame.minY) > 0.5
        || abs(current.height - baselineFrame.height) > 0.5
        || abs(current.width - baselineFrame.width) > 0.5
    {
      awaitingReflow = false
    } else {
      awaitingReflow = needsReflow
    }
    requestedIDRecovery = false
    moves.reset()
  }

  /// Preserves the current reading paragraph when leaving the page (e.g. opening an embedded post).
  func prepareForDisappear(
    store: ArticleReadingPositionStore?, owner: AccountRef, query: QueryIdentity
  ) {
    let anchor = pendingRestore ?? activeAnchor
    savedReturnAnchor = anchor
    if let anchor, anchor.scope.owner == owner {
      store?.save(anchor, for: owner, query: query)
    } else {
      store?.clear(for: owner, query: query)
    }
  }

  /// Arms restoration on return when an anchor was saved for this exact account & occurrence.
  @discardableResult
  func prepareForAppear(
    store: ArticleReadingPositionStore?, owner: AccountRef, query: QueryIdentity,
    currentLayout: ArticleLayoutSignature?, scrollContentHeight: CGFloat?
  ) -> Bool {
    configure(owner: owner)
    let layoutChangedWhileAway: Bool
    if let currentLayout, let previous = layoutSignature {
      layoutChangedWhileAway = currentLayout.differsMeaningfully(from: previous)
      if layoutChangedWhileAway { layoutSignature = currentLayout }
    } else {
      layoutChangedWhileAway = false
      if let currentLayout { layoutSignature = currentLayout }
    }
    let candidate = savedReturnAnchor ?? store?.anchor(for: owner, query: query)
    savedReturnAnchor = nil
    guard let candidate, candidate.scope.owner == owner else { return false }
    latchPendingRestore(
      candidate, awaitingReflow: layoutChangedWhileAway, scrollContentHeight: scrollContentHeight)
    return true
  }

  /// User drag/flick or explicit outline jump immediately cancels any pending restore so user
  /// scrolling is never fought or hijacked.
  func cancelRestore() {
    pendingRestore = nil
    preChangeFrame = nil
    preChangeContentHeight = nil
    blocksAwaitingWidthCatchup.removeAll()
    awaitingReflow = false
    requestedIDRecovery = false
    moves.reset()
  }

  func markReleased() {
    moves.released()
  }

  func nextRestoreAction(
    normalizedScrollOffset: CGFloat, range: ScrollOffsetRange?, measuredContentHeight: CGFloat?
  ) -> RestoreAction {
    guard let pending = pendingRestore else { return .none }
    if let trackedAccount, pending.scope.owner != trackedAccount {
      cancelRestore()
      return .none
    }
    if awaitingReflow {
      let frameChanged: Bool = {
        guard let currentFrame = blocks[pending.key], let previous = preChangeFrame else {
          return false
        }
        return abs(currentFrame.minY - previous.minY) > 0.5
          || abs(currentFrame.height - previous.height) > 0.5
          || abs(currentFrame.width - previous.width) > 0.5
      }()
      let heightChanged: Bool = {
        guard blocks[pending.key] == nil || preChangeFrame == nil,
          let measuredContentHeight, let preChangeContentHeight
        else { return false }
        return abs(measuredContentHeight - preChangeContentHeight) > 0.5
      }()
      if frameChanged || heightChanged {
        awaitingReflow = false
      } else {
        return .wait
      }
    }
    guard let frame = blocks[pending.key] else {
      guard !requestedIDRecovery else { return .wait }
      requestedIDRecovery = true
      return .scrollToID(pending.scrollAnchor)
    }
    guard let range, let measuredContentHeight,
      abs(range.contentHeight - Double(measuredContentHeight)) <= 1,
      measuredContentHeight + 1 >= frame.maxY
    else { return .wait }
    let rawTarget = pending.targetScrollOffset(for: frame)
    guard let clamped = range.clamped(rawTarget) else { return .wait }
    switch moves.step(toward: clamped, from: Double(normalizedScrollOffset)) {
    case .reached:
      storedActiveAnchor = ArticleParagraphAnchor(
        scope: pending.scope, articleID: pending.articleID, blockID: pending.blockID,
        offsetInBlock: pending.offsetInBlock, fractionInBlock: pending.fractionInBlock,
        capturedBlockFrame: frame)
      pendingAnchorViewport = nil
      pendingRestore = nil
      preChangeFrame = nil
      preChangeContentHeight = nil
      awaitingReflow = false
      requestedIDRecovery = false
      return .reached
    case .requested:
      return .wait
    case .move:
      return .scrollToY(clamped)
    case .stop:
      pendingRestore = nil
      preChangeFrame = nil
      preChangeContentHeight = nil
      awaitingReflow = false
      requestedIDRecovery = false
      return .stop
    }
  }

  private func scheduleActiveAnchorUpdate(normalizedScrollOffset: CGFloat, visibleHeight: CGFloat) {
    if normalizedScrollOffset <= 2 {
      storedActiveAnchor = nil
      pendingAnchorViewport = nil
      return
    }
    guard visibleHeight > 0, !blocks.isEmpty else { return }
    pendingAnchorViewport = (normalizedScrollOffset, visibleHeight)
  }

  private func resolveActiveAnchorIfNeeded() {
    guard let viewport = pendingAnchorViewport else { return }
    pendingAnchorViewport = nil
    guard viewport.offset > 2, viewport.visibleHeight > 0, !blocks.isEmpty else {
      if viewport.offset <= 2 { storedActiveAnchor = nil }
      return
    }
    blockIndex.rebuildIfNeeded(from: blocks)
    storedActiveAnchor = blockIndex.anchor(
      normalizedScrollOffset: viewport.offset, visibleHeight: viewport.visibleHeight)
  }
}

extension TimelinePageView {
  var currentArticleLayoutSignature: ArticleLayoutSignature? {
    guard measurements.containerWidth > 0, measurements.containerHeight > 0 else { return nil }
    return ArticleLayoutSignature(
      detailSize: typography.detailSize,
      lineHeight: readingLineHeight,
      dynamicType: dynamicType,
      containerWidth: min(measurements.containerWidth, ReadingStyle.readingWidth),
      containerHeight: measurements.containerHeight)
  }

  func observeArticleLayoutIfNeeded() {
    guard onScreen, let signature = currentArticleLayoutSignature else { return }
    if articleTracker.observeLayout(
      signature, scrollContentHeight: measurements.scrollContentHeight)
    {
      applyArticleRestoreIfNeeded()
    }
  }

  func applyArticleRestoreIfNeeded() {
    guard onScreen, !model.isViewportRetained,
      scrollPhase != .interacting, scrollPhase != .decelerating
    else { return }
    #if canImport(UIKit)
      if usesUIKitContainer {
        guard measurements.uiKitController?.canApplyArticleRestore == true else { return }
      }
    #endif
    switch articleTracker.nextRestoreAction(
      normalizedScrollOffset: measurements.normalizedScrollOffset,
      range: measurements.scrollRange,
      measuredContentHeight: measurements.scrollContentHeight)
    {
    case .none, .wait:
      break
    case .scrollToY(let offset):
      #if canImport(UIKit)
        if usesUIKitContainer {
          measurements.uiKitController?.applyArticleRestoreNormalizedOffset(CGFloat(offset))
          return
        }
      #endif
      clearCorrection()
      position.scrollTo(y: offset)
    case .scrollToID(let anchor):
      #if canImport(UIKit)
        if usesUIKitContainer {
          measurements.uiKitController?.scrollToArticleAnchor(anchor, animated: false)
          return
        }
      #endif
      clearCorrection()
      pendingArticleIDScroll = anchor
    case .reached, .stop:
      if !usesUIKitContainer, articleTracker.moves.keepsPoint {
        articleTracker.markReleased()
        position = ScrollPosition(idType: TimelineRowRenderingIdentity.self)
      }
    }
  }
}
