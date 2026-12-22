import RoostDomain
import RoostIdentity
import SwiftUI

struct PostReadingPage: View {
  let post: PostIdentity
  let account: AccountRef
  let reading: ReadingServices
  let media: MediaRoute?
  @State private var sort: ReplySort
  /// The order shown came from the account's saved preference or the reader's own choice.
  @State private var sortSettled: Bool
  @State private var replyOverride: Bool?
  @State private var translation = PostTranslationModel()
  init(post: PostIdentity, account: AccountRef, reading: ReadingServices, media: MediaRoute?) {
    self.post = post
    self.account = account
    self.reading = reading
    self.media = media
    // The page opens at once in the default order; a saved order is used when it is known.
    let ready =
      reading.preferences.account == account && reading.preferences.accountState == .ready
    _sort = State(
      initialValue: ready ? reading.preferences.replySort(for: account) : .relevance)
    _sortSettled = State(initialValue: ready)
  }
  var body: some View {
    page(sort)
      .onChange(of: reading.preferences.accountState, initial: true) {
        guard !sortSettled, reading.preferences.account == account,
          reading.preferences.accountState == .ready
        else { return }
        sortSettled = true
        let saved = reading.preferences.replySort(for: account)
        if saved != sort { sort = saved }
      }
      // A pushed profile or post leaves the translation request in place; it resumes on return.
      .task(id: translation.attempt) { await translation.run(using: reading.translator) }
  }
  private func page(_ current: ReplySort) -> some View {
    TimelinePageView(
      query: QueryIdentity(
        account: account.id, timeline: .post, owner: post.postID, sort: current.queryValue),
      account: account, reader: reading.reader, images: reading.images,
      environment: reading.network.environment, initialMedia: media, seen: reading.seen
    )
    .toolbar {
      if reading.preferences.automaticTranslation
        && reading.preferences.translationDisplayMode != .original
      {
        ToolbarItem(placement: .primaryAction) {
          ReadingMenu {
            let enabled = replyOverride ?? reading.preferences.autoTranslateReplies
            Button {
              replyOverride = !enabled
            } label: {
              if enabled {
                Label("Stop translating replies to this post", systemImage: "stop.circle")
              } else {
                Label("Translate replies to this post", systemImage: "translate")
              }
            }
            .accessibilityIdentifier("post-translate-replies")
          } label: {
            Label("More", systemImage: "ellipsis")
          }
          .secondaryToolbarTool()
          .accessibilityIdentifier("post-reading-options")
        }
      }
    }
    .transformEnvironment(\.postContext) {
      $0.focalPostTranslation = FocalPostTranslation(
        owner: account, post: post, model: translation, replies: replyOverride)
      $0.replyOrderControl = AnyView(replyOrder(current))
    }
  }
  private func replyOrder(_ current: ReplySort) -> some View {
    VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
      if reading.preferences.disabledKeys.contains(.replySort) {
        Text("Some saved settings require a newer version of Roost.")
          .font(ReadingStyle.metadata).foregroundStyle(.secondary)
      }
      ReadingMenu {
        Picker(
          "Reply order",
          selection: Binding(
            get: { current },
            set: {
              sortSettled = true
              sort = $0
            })
        ) {
          Text("Most relevant").tag(ReplySort.relevance)
          Text("Most recent").tag(ReplySort.recent)
          Text("Most liked").tag(ReplySort.likes)
        }
      } label: {
        // The order a tap changes, drawn as the profile's post order and Explore's segments.
        ReplyOrderLabel(title: title(current))
      }.accessibilityIdentifier("post-reply-sort")
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
  private func title(_ order: ReplySort) -> LocalizedStringKey {
    switch order {
    case .relevance: "Most relevant replies"
    case .recent: "Most recent replies"
    case .likes: "Most liked replies"
    }
  }
}

/// The reply order's current value, at the size of the post's quoted text above it.
private struct ReplyOrderLabel: View {
  let title: LocalizedStringKey
  @Environment(\.readingDisplay.typography) private var typography
  var body: some View {
    MenuValueLabel { Text(title) }.font(typography.secondary)
  }
}
