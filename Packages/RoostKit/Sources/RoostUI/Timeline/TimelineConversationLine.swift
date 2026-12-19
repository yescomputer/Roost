import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

/// Describes vertical thread connectivity for a single post child inside a conversation module.
nonisolated struct TimelineConversationConnection: Sendable, Equatable {
  let connectsAbove: Bool
  let connectsBelow: Bool
  let hasGapAbove: Bool
  let hasGapBelow: Bool
  let threadTarget: PostIdentity?
  /// The line above joins this post straight to the post it replies to.
  var repliesAbove = false

  var isConnected: Bool { connectsAbove || connectsBelow || hasGapAbove || hasGapBelow }

  static let none = Self(
    connectsAbove: false, connectsBelow: false, hasGapAbove: false, hasGapBelow: false,
    threadTarget: nil)
}

/// Computes thread connector lines and omitted-post gap cues across multi-post timeline modules.
nonisolated enum TimelineConversationLayout {
  static func connections(for row: TimelineEntryRow, timeline: TimelineKind) -> [String:
    TimelineConversationConnection]
  {
    guard row.children.count > 1, row.purpose != .followRecommendation else { return [:] }
    var postIndices: [Int] = []
    for (index, child) in row.children.enumerated() {
      if case .post = child.content { postIndices.append(index) }
    }
    guard postIndices.count > 1 else { return [:] }

    var above = Set<Int>()
    var below = Set<Int>()
    var gapAbove = Set<Int>()
    var gapBelow = Set<Int>()
    var repliesAbove = Set<Int>()
    var targets: [Int: PostIdentity] = [:]

    for pairIndex in 0..<(postIndices.count - 1) {
      let prevIndex = postIndices[pairIndex]
      let nextIndex = postIndices[pairIndex + 1]
      guard case .post(let prev) = row.children[prevIndex].content,
        case .post(let next) = row.children[nextIndex].content
      else { continue }

      let directlyLinked = prev.id != nil && next.replyTo == prev.id
      let sharedConversation =
        (next.conversation != nil && next.conversation == prev.conversation)
        || (prev.id != nil && next.conversation == prev.id)
      let inPostDetail = timeline == .post
      guard directlyLinked || sharedConversation || inPostDetail else { continue }

      let hasIntermediateGapChild = ((prevIndex + 1)..<nextIndex).contains { idx in
        if case .gap = row.children[idx].content { return true }
        return false
      }
      let hasWindowGap = row.windowGaps.contains(row.children[nextIndex].id)
      let hasImplicitReplyGap =
        !directlyLinked && sharedConversation && next.replyTo != nil && prev.id != nil

      if hasIntermediateGapChild || hasWindowGap || hasImplicitReplyGap {
        gapBelow.insert(prevIndex)
        gapAbove.insert(nextIndex)
        if let target = next.conversation ?? prev.conversation ?? prev.id ?? next.id {
          targets[nextIndex] = target
        }
      } else {
        below.insert(prevIndex)
        above.insert(nextIndex)
        if directlyLinked { repliesAbove.insert(nextIndex) }
      }
    }

    var result: [String: TimelineConversationConnection] = [:]
    for index in postIndices {
      let id = row.children[index].id
      let connection = TimelineConversationConnection(
        connectsAbove: above.contains(index),
        connectsBelow: below.contains(index),
        hasGapAbove: gapAbove.contains(index),
        hasGapBelow: gapBelow.contains(index),
        threadTarget: targets[index],
        repliesAbove: repliesAbove.contains(index))
      if connection.isConnected { result[id] = connection }
    }
    return result
  }

  /// "Replying to @x" names a post the reader cannot see. It stays off when the line above
  /// joins the post to the one it replies to, and on a post page for a reply to the post itself.
  static func showsReplyingTo(
    _ post: PostRowModel, connection: TimelineConversationConnection, focalPostID: String?
  ) -> Bool {
    guard post.replyHandle != nil, let parent = post.replyTo else { return false }
    if connection.repliesAbove { return false }
    if let focalPostID, parent.postID == focalPostID { return false }
    return true
  }

  /// Whether a `.gap` child sits between two posts in a conversation module.
  static func isConversationGap(at index: Int, in row: TimelineEntryRow) -> Bool {
    guard row.children.indices.contains(index), case .gap = row.children[index].content else {
      return false
    }
    let hasPostBefore = row.children[..<index].contains {
      if case .post = $0.content { true } else { false }
    }
    let hasPostAfter = row.children[(index + 1)...].contains {
      if case .post = $0.content { true } else { false }
    }
    return hasPostBefore && hasPostAfter
  }
}

/// The lines of a conversation in the avatar column, drawn over the row rather than set in it,
/// so a post's avatar stays level with its name wherever it sits in a thread. The line above
/// reaches up through the spacing between posts to meet the line below the post before; the
/// line below runs from under the avatar to the post's bottom. Both stop `inlineGap` short of
/// the avatar.
struct TimelineConversationLines: View {
  let connection: TimelineConversationConnection
  var below = true
  @Environment(\.readingDisplay.density) private var density

  var body: some View {
    let gap = ReadingStyle.inlineGap
    let between = ReadingLayout(density).moduleSpacing
    ZStack(alignment: .top) {
      if connection.connectsAbove || connection.hasGapAbove {
        TimelineConversationLineSegment(dashed: connection.hasGapAbove)
          .frame(height: between - gap)
          .offset(y: -between)
      }
      if below, connection.connectsBelow || connection.hasGapBelow {
        TimelineConversationLineSegment(dashed: connection.hasGapBelow)
          .padding(.top, ReadingStyle.avatar + gap)
      }
    }
    .frame(width: ReadingStyle.avatar)
    .frame(maxHeight: .infinity, alignment: .top)
    .allowsHitTesting(false)
  }
}

/// Vertical thread connector stroke rendered in the avatar column: `connectorWidth` in the
/// separator colour, the one line spec for threads (dividers and card edges are hairlines).
struct TimelineConversationLineSegment: View {
  let dashed: Bool

  var body: some View {
    GeometryReader { geometry in
      Path { path in
        let midX = geometry.size.width / 2
        path.move(to: CGPoint(x: midX, y: 0))
        path.addLine(to: CGPoint(x: midX, y: geometry.size.height))
      }
      .stroke(
        .separator,
        style: StrokeStyle(
          lineWidth: PostRowMetrics.connectorWidth, lineCap: .round, dash: dashed ? [3, 4] : []))
    }
    .frame(width: ReadingStyle.avatar)
    .accessibilityHidden(true)
  }
}

/// "Posts in between are not shown" inside a conversation: a dashed line in the avatar column
/// that continues the thread through the spacing above, and a quiet link title on the text's edge,
/// across a 44 pt target. Both an omitted earlier reply and a "Show more replies" gap use it.
struct TimelineConversationGapLabel: View {
  let title: LocalizedStringKey
  @Environment(\.readingDisplay) private var display

  var body: some View {
    let layout = ReadingLayout(display.density)
    HStack(spacing: layout.columnSpacing) {
      Color.clear.frame(width: ReadingStyle.avatar)
      Text(title).font(display.typography.metadata).foregroundStyle(display.link)
      Spacer(minLength: 0)
    }
    .frame(minHeight: ReadingStyle.minimumTap)
    .overlay(alignment: .topLeading) {
      TimelineConversationLineSegment(dashed: true).padding(.top, -layout.moduleSpacing)
    }
    .contentShape(Rectangle())
  }
}

/// Tappable continuation cue shown when posts in a conversation module omit earlier replies.
struct TimelineConversationGapCueView: View {
  let target: PostIdentity
  let open: (PostIdentity) -> Void

  var body: some View {
    Button {
      open(target)
    } label: {
      TimelineConversationGapLabel(title: "View earlier posts")
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("timeline-thread-gap")
  }
}

/// "Show more replies" between two posts of a conversation: the cue's look while it can load,
/// and the list's inline loading or failure while it does.
struct TimelineConversationGapControl: View {
  let state: DirectionLoadState?
  let load: () -> Void

  var body: some View {
    if state.isLoading {
      InlineState(loading: Text("Loading…"))
    } else if case .failed(let failure) = state {
      InlineState(
        failure: Text(TimelineFailureLabel.key(failure)), retry: RetryAction(perform: load))
    } else if state != .exhausted {
      Button(action: load) {
        TimelineConversationGapLabel(title: "Show more replies")
      }
      .buttonStyle(.plain)
    }
  }
}
