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
  private var liveFrames: [SessionKey: [String: CGRect]] = [:]

  public init() {}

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
    guard frame.height > 0, frame.minY.isFinite else { return }
    liveFrames[SessionKey(owner: owner, query: query), default: [:]][blockID] = frame
  }

  func liveBlockFrame(_ blockID: String, for owner: AccountRef, query: QueryIdentity) -> CGRect? {
    liveFrames[SessionKey(owner: owner, query: query)]?[blockID]
  }

  func clear(for owner: AccountRef, query: QueryIdentity) {
    let key = SessionKey(owner: owner, query: query)
    anchors.removeValue(forKey: key)
    liveFrames.removeValue(forKey: key)
  }

  public func retain(_ activeOwners: Set<AccountRef>) {
    anchors = anchors.filter { activeOwners.contains($0.key.owner) }
    liveFrames = liveFrames.filter { activeOwners.contains($0.key.owner) }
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

  private var scope: AccountScope?
  private(set) var blocks: [ArticleBlockKey: CGRect] = [:]
  private(set) var activeAnchor: ArticleParagraphAnchor?
  private(set) var pendingRestore: ArticleParagraphAnchor?
  private(set) var layoutSignature: ArticleLayoutSignature?
  private var savedReturnAnchor: ArticleParagraphAnchor?
  private var preChangeFrame: CGRect?
  private var preChangeContentHeight: CGFloat?
  private var awaitingReflow = false
  private var requestedIDRecovery = false
  private(set) var moves = ScrollCorrectionMoves()

  var trackedAccount: AccountRef? { scope?.account }

  func configure(owner: AccountRef) {
    if scope?.account != owner {
      reset()
      scope = AccountScope(account: owner)
    }
  }

  func reset() {
    blocks.removeAll()
    activeAnchor = nil
    pendingRestore = nil
    savedReturnAnchor = nil
    layoutSignature = nil
    preChangeFrame = nil
    preChangeContentHeight = nil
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
    blocks[key] = frame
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
    // If SwiftUI delivers a resized block frame before onScrollGeometryChange updates container
    // width, latch the previous paragraph anchor before overwriting block frames.
    if pendingRestore == nil, let existing = blocks[key], existing.width > 0, frame.width > 0,
      abs(existing.width - frame.width) > 0.5, let anchor = activeAnchor
    {
      latchPendingRestore(
        anchor, awaitingReflow: true, scrollContentHeight: scrollContentHeight)
    }
    blocks[key] = frame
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
    updateActiveAnchor(normalizedScrollOffset: normalizedScrollOffset, visibleHeight: visibleHeight)
  }

  /// Updates the active paragraph anchor while the reader scrolls normally.
  func observeScroll(normalizedScrollOffset: CGFloat, visibleHeight: CGFloat) {
    moves.reported()
    guard pendingRestore == nil else { return }
    updateActiveAnchor(normalizedScrollOffset: normalizedScrollOffset, visibleHeight: visibleHeight)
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
    let baselineFrame =
      anchor.capturedBlockFrame.height > 0 ? anchor.capturedBlockFrame : blocks[anchor.key]
    pendingRestore = anchor
    preChangeFrame = baselineFrame
    preChangeContentHeight = scrollContentHeight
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
      }()
      let heightChanged: Bool = {
        guard let measuredContentHeight, let preChangeContentHeight else { return false }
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
      abs(range.contentHeight - Double(measuredContentHeight)) <= 1
    else { return .wait }
    let rawTarget = pending.targetScrollOffset(for: frame)
    guard let clamped = range.clamped(rawTarget) else { return .wait }
    switch moves.step(toward: clamped, from: Double(normalizedScrollOffset)) {
    case .reached:
      activeAnchor = ArticleParagraphAnchor(
        scope: pending.scope, articleID: pending.articleID, blockID: pending.blockID,
        offsetInBlock: pending.offsetInBlock, fractionInBlock: pending.fractionInBlock,
        capturedBlockFrame: frame)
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

  private func updateActiveAnchor(normalizedScrollOffset: CGFloat, visibleHeight: CGFloat) {
    guard normalizedScrollOffset > 2, visibleHeight > 0, !blocks.isEmpty else {
      if normalizedScrollOffset <= 2 { activeAnchor = nil }
      return
    }
    // One pass over the measured blocks: the article's top and bottom, and the topmost block
    // still crossing the reading line (ties within half a point go to the lower block ID).
    let readingLine = normalizedScrollOffset + 8
    var top = CGFloat.infinity
    var bottom = -CGFloat.infinity
    var chosen: (key: ArticleBlockKey, value: CGRect)?
    for block in blocks {
      top = min(top, block.value.minY)
      bottom = max(bottom, block.value.maxY)
      guard block.value.maxY > readingLine else { continue }
      if let current = chosen {
        let earlier =
          abs(block.value.minY - current.value.minY) > 0.5
          ? block.value.minY < current.value.minY : block.key.blockID < current.key.blockID
        if earlier { chosen = (block.key, block.value) }
      } else {
        chosen = (block.key, block.value)
      }
    }
    // If the reader scrolled past the entire article (e.g. into replies), stop holding an
    // article paragraph anchor so changing font size in replies doesn't jump back up.
    // If the article hasn't reached the upper reading area yet, keep anchor nil.
    guard bottom > readingLine, top <= normalizedScrollOffset + visibleHeight * 0.5,
      let chosen
    else {
      activeAnchor = nil
      return
    }
    let offsetInBlock = normalizedScrollOffset - chosen.value.minY
    let fractionInBlock: CGFloat =
      offsetInBlock >= 0 ? min(1, max(0, offsetInBlock / max(1, chosen.value.height))) : 0
    activeAnchor = ArticleParagraphAnchor(
      scope: chosen.key.scope, articleID: chosen.key.articleID, blockID: chosen.key.blockID,
      offsetInBlock: offsetInBlock, fractionInBlock: fractionInBlock,
      capturedBlockFrame: chosen.value)
  }
}

extension TimelinePageView {
  var currentArticleLayoutSignature: ArticleLayoutSignature? {
    guard measurements.containerWidth > 0, measurements.containerHeight > 0 else { return nil }
    return ArticleLayoutSignature(
      detailSize: typography.detailSize,
      lineHeight: readingLineHeight,
      dynamicType: dynamicType,
      containerWidth: measurements.containerWidth,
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
    switch articleTracker.nextRestoreAction(
      normalizedScrollOffset: measurements.normalizedScrollOffset,
      range: measurements.scrollRange,
      measuredContentHeight: measurements.scrollContentHeight)
    {
    case .none, .wait:
      break
    case .scrollToY(let offset):
      clearCorrection()
      position.scrollTo(y: offset)
    case .scrollToID(let anchor):
      clearCorrection()
      pendingArticleIDScroll = anchor
    case .reached, .stop:
      if articleTracker.moves.keepsPoint {
        articleTracker.markReleased()
        position = ScrollPosition(idType: TimelineRowRenderingIdentity.self)
      }
    }
  }
}
