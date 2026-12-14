import CoreGraphics
import Foundation
import RoostDomain
public import RoostIdentity

/// Captures the reader's current paragraph position within a split expanded Article using
/// list-item identity rather than per-block geometry callbacks.
nonisolated struct ArticleParagraphAnchor: Equatable, Sendable {
  let owner: AccountRef
  let articleID: String
  let blockID: String
  /// `visibleTop - itemFrame.minY` when captured (`>= 0`).
  let offsetInBlock: CGFloat
  /// Clamped `0...1` fraction scrolled through `itemFrame.height` when captured.
  let fractionInBlock: CGFloat

  init(
    owner: AccountRef,
    articleID: String,
    blockID: String,
    offsetInBlock: CGFloat = 0,
    fractionInBlock: CGFloat = 0
  ) {
    self.owner = owner
    self.articleID = articleID
    self.blockID = blockID
    self.offsetInBlock = offsetInBlock.isFinite ? max(0, offsetInBlock) : 0
    self.fractionInBlock = fractionInBlock.isFinite ? min(1, max(0, fractionInBlock)) : 0
  }

  func listItemID(for rowIdentity: TimelineRowRenderingIdentity) -> TimelineListItemID {
    .articleBlock(row: rowIdentity, articleID: articleID, blockID: blockID)
  }

  func visualAnchor(for rowIdentity: TimelineRowRenderingIdentity) -> TimelineVisualAnchor {
    TimelineVisualAnchor(
      itemID: listItemID(for: rowIdentity),
      intraRowOffset: offsetInBlock,
      intraRowFraction: fractionInBlock)
  }

  func resolvedIntraItemOffset(itemHeight: CGFloat, useFraction: Bool) -> CGFloat {
    let height = itemHeight.isFinite ? max(0, itemHeight) : 0
    if useFraction {
      return fractionInBlock * height
    }
    return height > 0 ? min(offsetInBlock, height) : offsetInBlock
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

  public init() {}

  func save(_ anchor: ArticleParagraphAnchor, for owner: AccountRef, query: QueryIdentity) {
    guard anchor.owner == owner else { return }
    anchors[SessionKey(owner: owner, query: query)] = anchor
  }

  func anchor(for owner: AccountRef, query: QueryIdentity) -> ArticleParagraphAnchor? {
    guard let saved = anchors[SessionKey(owner: owner, query: query)],
      saved.owner == owner
    else { return nil }
    return saved
  }

  func clear(for owner: AccountRef, query: QueryIdentity) {
    anchors.removeValue(forKey: SessionKey(owner: owner, query: query))
  }

  public func retain(_ activeOwners: Set<AccountRef>) {
    anchors = anchors.filter { activeOwners.contains($0.key.owner) }
  }

  public func clear() {
    anchors.removeAll()
  }
}

/// Pure UIKit-free splitting plan turning a focal detail post with an expanded Article body into
/// an ordered sequence of list items: header -> deduplicated paragraph blocks -> tail.
nonisolated struct TimelineArticleSplitPlan: Equatable, Sendable {
  nonisolated enum Segment: Equatable, Sendable {
    case header(TimelineListItemID)
    case block(TimelineListItemID, blockIndex: Int, blockID: String)
    case tail(TimelineListItemID)

    var itemID: TimelineListItemID {
      switch self {
      case .header(let id), .block(let id, _, _), .tail(let id): id
      }
    }
  }

  let rowIdentity: TimelineRowRenderingIdentity
  let articleID: String
  let focalChildIndex: Int?
  let segments: [Segment]

  var itemIDs: [TimelineListItemID] { segments.map(\.itemID) }

  /// Splits a formal `TimelineEntryRow` when it is the focal post on a `.post` detail page, is
  /// available, is not currently hidden by a filter, and carries an expanded `ArticleBody`.
  static func resolve(
    row: TimelineEntryRow,
    query: QueryIdentity,
    revealedPosts: Set<String>
  ) -> Self? {
    guard query.timeline == .post, let focalPostID = query.owner else { return nil }
    guard let focalChildID = row.focalChildID,
      let childIndex = row.children.firstIndex(where: { $0.id == focalChildID }),
      case .post(let post) = row.children[childIndex].content,
      post.id?.postID == focalPostID
    else { return nil }
    if post.filtered != nil, !revealedPosts.contains(focalPostID) { return nil }
    return resolve(
      post: post,
      rowIdentity: row.renderingIdentity,
      focalChildIndex: childIndex)
  }

  /// Splits a preheated focal `PostRowModel` under `.focal(query, account)` so every header,
  /// paragraph, and tail item keeps the exact same `TimelineListItemID` when formal rows arrive.
  static func resolvePreheated(
    post: PostRowModel,
    query: QueryIdentity,
    account: AccountRef
  ) -> Self? {
    guard query.timeline == .post else { return nil }
    return resolve(
      post: post,
      rowIdentity: .focal(query, account),
      focalChildIndex: nil)
  }

  private static func resolve(
    post: PostRowModel,
    rowIdentity: TimelineRowRenderingIdentity,
    focalChildIndex: Int?
  ) -> Self? {
    guard post.available, let article = post.article, let body = article.body else { return nil }
    var segments: [Segment] = []
    segments.reserveCapacity(body.blocks.count + 2)
    segments.append(.header(.row(rowIdentity)))
    var seenBlockIDs: Set<String> = []
    seenBlockIDs.reserveCapacity(body.blocks.count)
    for (index, block) in body.blocks.enumerated() {
      guard seenBlockIDs.insert(block.id).inserted else { continue }
      segments.append(
        .block(
          .articleBlock(row: rowIdentity, articleID: article.id, blockID: block.id),
          blockIndex: index,
          blockID: block.id))
    }
    segments.append(.tail(.articleTail(row: rowIdentity, articleID: article.id)))
    return Self(
      rowIdentity: rowIdentity,
      articleID: article.id,
      focalChildIndex: focalChildIndex,
      segments: segments)
  }

  /// Resolves an outline navigation target (`ArticleScrollTarget`) to its list item ID.
  static func itemID(
    for target: ArticleScrollTarget,
    rowIdentity: TimelineRowRenderingIdentity
  ) -> TimelineListItemID {
    switch target {
    case .beginning:
      return .row(rowIdentity)
    case .block(let articleID, let blockID):
      return .articleBlock(row: rowIdentity, articleID: articleID, blockID: blockID)
    }
  }
}

/// Pure UIKit-free conversions between list visual anchors (which may rest on a split Article
/// paragraph or tail), persisted entry-based `ViewportAnchor`, and `ArticleParagraphAnchor`.
nonisolated enum TimelineViewportAnchorMapper {
  /// Converts a live list visual anchor into the model's entry-based `ViewportAnchor` without
  /// changing persistence format. A split Article paragraph or tail maps to its equivalent pixel
  /// offset from the top of the owning focal row's header item.
  static func modelAnchor(
    from visual: TimelineVisualAnchor,
    items: [TimelineListItemID],
    frames: [CGRect],
    entryIDForRow: (TimelineRowRenderingIdentity) -> String?
  ) -> ViewportAnchor? {
    guard let rowID = visual.itemID.renderingIdentity,
      let entryID = entryIDForRow(rowID)
    else { return nil }
    switch visual.itemID {
    case .row:
      return ViewportAnchor(entryID: entryID, offset: Double(max(0, visual.intraRowOffset)))
    case .articleBlock, .articleTail:
      guard items.count == frames.count,
        let headerIndex = items.firstIndex(of: .row(rowID)),
        let itemIndex = items.firstIndex(of: visual.itemID)
      else {
        return ViewportAnchor(entryID: entryID, offset: Double(max(0, visual.intraRowOffset)))
      }
      let equivalent =
        (frames[itemIndex].minY - frames[headerIndex].minY) + max(0, visual.intraRowOffset)
      return ViewportAnchor(entryID: entryID, offset: Double(max(0, equivalent)))
    default:
      return nil
    }
  }

  /// Maps a model `ViewportAnchor` back to the specific list item (header, paragraph block, or
  /// tail) and intra-item offset when layout frames for that split row are available.
  static func visualTarget(
    for anchor: ViewportAnchor,
    rowIdentity: TimelineRowRenderingIdentity,
    items: [TimelineListItemID],
    frames: [CGRect]
  ) -> TimelineVisualAnchor? {
    let headerID = TimelineListItemID.row(rowIdentity)
    guard let headerIndex = items.firstIndex(of: headerID) else { return nil }
    let rawOffset = anchor.offset.isFinite ? max(0, CGFloat(anchor.offset)) : 0
    guard rawOffset > 0.5, items.count == frames.count else {
      return TimelineVisualAnchor(itemID: headerID, intraRowOffset: rawOffset)
    }
    let targetY = frames[headerIndex].minY + rawOffset
    var lastOwnedIndex = headerIndex
    for index in headerIndex..<items.count {
      guard items[index].renderingIdentity == rowIdentity else { break }
      lastOwnedIndex = index
      let frame = frames[index]
      if frame.maxY > targetY + 0.5 {
        let intra = max(0, targetY - frame.minY)
        let fraction = frame.height > 0 ? min(1, max(0, intra / frame.height)) : 0
        return TimelineVisualAnchor(
          itemID: items[index], intraRowOffset: intra, intraRowFraction: fraction)
      }
    }
    let lastFrame = frames[lastOwnedIndex]
    let intra = max(0, targetY - lastFrame.minY)
    let fraction = lastFrame.height > 0 ? min(1, max(0, intra / lastFrame.height)) : 0
    return TimelineVisualAnchor(
      itemID: items[lastOwnedIndex], intraRowOffset: intra, intraRowFraction: fraction)
  }

  /// Extracts a persistable `ArticleParagraphAnchor` when the live visual anchor rests inside a
  /// split Article paragraph block; returns `nil` when on the header, tail, or replies.
  static func articleParagraphAnchor(
    from visual: TimelineVisualAnchor?,
    owner: AccountRef
  ) -> ArticleParagraphAnchor? {
    guard let visual,
      case .articleBlock(_, let articleID, let blockID) = visual.itemID
    else { return nil }
    return ArticleParagraphAnchor(
      owner: owner,
      articleID: articleID,
      blockID: blockID,
      offsetInBlock: visual.intraRowOffset,
      fractionInBlock: visual.intraRowFraction)
  }
}
