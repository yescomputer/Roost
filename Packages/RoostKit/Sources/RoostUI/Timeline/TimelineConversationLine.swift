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

/// Vertical thread connector stroke rendered in the avatar column.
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
        Color.secondary.opacity(0.35),
        style: StrokeStyle(
          lineWidth: 2, lineCap: .round, dash: dashed ? [3, 4] : []))
    }
    .frame(width: ReadingStyle.avatar)
    .accessibilityHidden(true)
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
      HStack(alignment: .center, spacing: ReadingStyle.columnSpacing) {
        TimelineConversationLineSegment(dashed: true)
          .frame(height: 24)
        Text("View earlier posts")
          .font(ReadingStyle.metadata)
          .foregroundStyle(.tint)
        Spacer(minLength: 0)
      }
      .frame(minHeight: 36)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("timeline-thread-gap")
  }
}
