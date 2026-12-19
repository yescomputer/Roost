import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

/// The post a post page's reply bar answers: the focused post, once it is known to be there, to
/// be by someone with a handle, and to take a reply from this page.
nonisolated struct PostReplyTarget: Equatable, Sendable {
  let post: PostIdentity
  /// The author's handle, without the @.
  let handle: String
  let context: ComposeContext

  /// Nil while the focused post is unknown or still loading without its author, when it is
  /// unavailable or deleted, an earlier version, or when the page cannot open the editor. Who
  /// may reply is X's to say when the reply is sent, as for the reply button: the bar is there
  /// exactly when the focused post's reply button opens the editor.
  static func resolve(_ post: PostRowModel?, canCompose: Bool) -> PostReplyTarget? {
    guard canCompose, let post, let id = post.id, post.available, !post.deletedByYou,
      !post.readOnlyHistory, let handle = post.author?.username, !handle.isEmpty
    else { return nil }
    return PostReplyTarget(post: id, handle: handle, context: ComposeContext(post))
  }
}

extension TimelinePageView {
  /// The focused post of a post page as its row shows it, or as the timeline that opened the
  /// page showed it while the page loads.
  var focalPostRow: PostRowModel? {
    guard query.timeline == .post, let focalPostID = query.owner else { return nil }
    if let focalEntry = model.focalEntry, let rowIndex = model.rowIndices[focalEntry],
      rows.indices.contains(rowIndex)
    {
      for child in rows[rowIndex].children {
        if case .post(let post) = child.content, post.id?.postID == focalPostID, !post.isRepost {
          return post
        }
      }
    }
    return preheatedDisplay.post
  }
}

/// A post page's way to reply without finding the reply button: a glass capsule fixed over the
/// page's bottom edge with the account's picture and "Reply to @handle…". It opens the same
/// editor as the reply button (drafts, checks and confirmation included), as a sheet. It is a
/// `safeAreaBar`, so it comes and goes with the page as it is pushed or popped, and the list
/// keeps its last reply clear of it (`pageStatusBars`). The tab's bottom notice floats above it
/// (`BottomBarClearance`).
struct PostReplyBarHost: ViewModifier {
  /// A post page; every other timeline page keeps its bottom edge as it is.
  let enabled: Bool
  /// The focused post (`focalPostRow`).
  let post: PostRowModel?
  let account: AccountRef
  @Environment(\.postActions.compose) private var compose
  @Environment(\.postContext.bottomBarClearance) private var clearance
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var token = UUID()
  @State private var height: CGFloat = 0
  @State private var shown = false

  func body(content: Content) -> some View {
    if enabled {
      bar(content)
    } else {
      content
    }
  }

  private func bar(_ content: Content) -> some View {
    let target = PostReplyTarget.resolve(post, canCompose: compose != nil)
    return
      content
      .pageStatusBars(edge: .bottom) {
        ZStack {
          if let target {
            PostReplyBar(target: target, account: account)
              .transition(ReadingStyle.glassArrival(from: .bottom, reduced: reduceMotion))
          }
        }
        // The bar slides in once the focused post is known and out if it goes; a page that
        // opens with the post already known shows it from its first frame.
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: target?.post)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
      }
      .onAppear {
        shown = true
        claim()
      }
      .onDisappear {
        shown = false
        clearance?.release(token)
      }
      .onChange(of: height) { claim() }
  }

  private func claim() {
    guard shown, let clearance else { return }
    if height > 0.5 {
      clearance.claim(token, height: height)
    } else {
      clearance.release(token)
    }
  }
}

#if canImport(UIKit)
  struct PostReplyBar: View {
    let target: PostReplyTarget
    let account: AccountRef
    @Environment(\.postActions.compose) private var compose
    @Environment(\.readingAccount.composerAccount) private var composerAccount
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
      Button {
        compose?.open(.reply(target.post), target.context)
      } label: {
        HStack(spacing: ReadingStyle.columnSpacing) {
          ComposerAccountAvatar(
            account: composerAccount, owner: account, size: PostReplyBarMetrics.avatar)
          // At accessibility sizes the handle would not fit beside the picture: "Reply" alone.
          Group {
            if dynamicType.isAccessibilitySize {
              Text("Reply")
            } else {
              Text("Reply to @\(target.handle)…")
            }
          }
          .foregroundStyle(Color(uiColor: .secondaryLabel))
          .lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, PostReplyBarMetrics.avatarInset)
        .padding(.trailing, ReadingStyle.cardInset)
        .frame(minHeight: ReadingStyle.minimumTap)
        .contentShape(Capsule())
      }
      .buttonStyle(.plain)
      .floatingGlass(in: Capsule(), interactive: true)
      .accessibilityLabel(Text("Reply to @\(target.handle)"))
      .accessibilityIdentifier("post-reply-bar")
      .padding(.vertical, ReadingStyle.columnSpacing)
      .readingColumn()
    }
  }

#else
  struct PostReplyBar: View {
    let target: PostReplyTarget
    let account: AccountRef
    var body: some View { EmptyView() }
  }
#endif

nonisolated enum PostReplyBarMetrics {
  /// The account's picture inside the 44 pt capsule, with the same margin on every side.
  static let avatar: CGFloat = 32
  static let avatarInset: CGFloat = (ReadingStyle.minimumTap - avatar) / 2
}
