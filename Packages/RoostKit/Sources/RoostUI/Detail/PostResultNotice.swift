import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import SwiftUI

nonisolated struct PostResultNoticeLocation: Equatable, Sendable {
  let tab: AppTab
  let path: [AppRoute]
}

nonisolated struct PostResultNotice: Equatable {
  enum Kind: Equatable {
    case post, reply, quote, thread, deleted, xDraft, localCopy, localCopyFailed, draftSaved
    case scheduled(Date)
  }
  let id = UUID()
  let owner: AccountRef
  let tab: AppTab
  let kind: Kind
  let post: PostIdentity?

  /// `shown` is the page the reader comes back to. Under the post just answered that page
  /// links to the reply itself, so the notice only confirms it.
  init(
    owner: AccountRef, tab: AppTab, target: DraftTarget, post: PostIdentity, shown: AppRoute? = nil
  ) {
    self.owner = owner
    self.tab = tab
    var linked: PostIdentity? = post
    if case .reply(let parent) = target, case .post(let page, _)? = shown, page == parent {
      linked = nil
    }
    self.post = linked
    switch target {
    case .reply: kind = .reply
    case .quote: kind = .quote
    default: kind = .post
    }
  }
  init(owner: AccountRef, tab: AppTab, kind: Kind, post: PostIdentity? = nil) {
    self.owner = owner
    self.tab = tab
    self.kind = kind
    self.post = post
  }
  init(localCopy result: UnsentPostsModel.LocalCopyResult, owner: AccountRef, tab: AppTab) {
    self.init(owner: owner, tab: tab, kind: result.saved ? .localCopy : .localCopyFailed)
  }
  init?(unsent snapshot: UnsentTaskSnapshot, owner: AccountRef, tab: AppTab) {
    guard snapshot.outcome == .confirmed, snapshot.draft.owner == owner.id,
      let receipt = snapshot.receipt, receipt.owner == owner, receipt.draftID == snapshot.id
    else { return nil }
    let kind: Kind
    switch receipt.operation {
    case .createDraft, .editDraft: kind = .xDraft
    case .publishDraft:
      switch snapshot.draft.target {
      case .reply: kind = .reply
      case .quote: kind = .quote
      default: kind = .post
      }
      self.init(owner: owner, tab: tab, kind: kind, post: receipt.publishedPost)
      return
    case .createScheduled(let seconds), .editScheduled(_, let seconds):
      kind = .scheduled(Date(timeIntervalSince1970: Double(seconds)))
    default: return nil
    }
    self.init(owner: owner, tab: tab, kind: kind)
  }
  /// The same news again, for the page a confirmed post leads to: opening that page is the
  /// post's own doing and must not take its confirmation away.
  func reissued() -> Self { Self(owner: owner, tab: tab, kind: kind, post: post) }
  func visible(owner: AccountRef, tab: AppTab) -> Bool { self.owner == owner && self.tab == tab }

  /// Returns how long the notice stays visible before auto-dismissing, or `nil` when it remains
  /// until manually dismissed. Publication notices with a post link stay for 10 s; other
  /// auto-dismissing notices stay for 5 s; VoiceOver disables auto-dismiss entirely.
  func autoDismissDelay(draftsVisible: Bool, voiceOverRunning: Bool) -> Duration? {
    if voiceOverRunning { return nil }
    if post != nil {
      switch kind {
      case .post, .reply, .quote, .thread: return .seconds(10)
      default: return nil
      }
    }
    guard kind != .draftSaved || draftsVisible else { return nil }
    return .seconds(5)
  }

  /// Dismisses publication notices with a post link once the reader switches tabs or pushes/pops
  /// a route so the banner does not linger across unrelated pages.
  func shouldDismissOnNavigation(
    from origin: PostResultNoticeLocation, to current: PostResultNoticeLocation
  ) -> Bool {
    guard post != nil else { return false }
    switch kind {
    case .post, .reply, .quote, .thread: return origin != current
    default: return false
    }
  }
  var title: LocalizedStringKey {
    switch kind {
    case .post: "Post published"
    case .reply: "Reply published"
    case .quote: "Quote published"
    case .thread: "Thread posted"
    case .deleted: "Post deleted"
    case .xDraft: "Saved to X drafts"
    case .draftSaved: "Saved to drafts"
    case .localCopy: "Local copy saved"
    case .localCopyFailed: "The local copy could not be saved. Try again."
    case .scheduled(let date):
      "Scheduled for \(ReadingDateFormat.absolute(date, includesTime: true))"
    }
  }
}

struct PostResultNoticeView: View {
  let notice: PostResultNotice
  let open: () -> Void
  let dismiss: () -> Void
  /// A saved-draft notice offers Drafts unless they are already on screen.
  var opensDrafts = false
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    NoticeCardLayout(stacked: dynamicType.isAccessibilitySize, tone: tone, noticeID: notice.id) {
      title
    } actions: {
      actions
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("post-result-notice")
  }
  private var tone: NoticeTone { notice.kind == .localCopyFailed ? .failure : .success }
  private var title: some View {
    Label {
      Text(notice.title)
    } icon: {
      Image(systemName: tone.symbol).foregroundStyle(tone.color)
    }
    .foregroundStyle(Color.primary)
  }
  @ViewBuilder private var actions: some View {
    if notice.post != nil {
      Button(action: open) {
        Text(notice.kind == .thread ? "View thread" : "View post")
          .minimumTapTarget()
      }
    } else if notice.kind == .draftSaved, opensDrafts {
      Button(action: open) {
        Text("View drafts").minimumTapTarget()
      }.accessibilityIdentifier("post-result-drafts")
    }
    NoticeDismissButton(identifier: "post-result-dismiss", action: dismiss)
  }
}
