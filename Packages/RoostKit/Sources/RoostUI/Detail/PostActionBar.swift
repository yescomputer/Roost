import RoostDomain
import SwiftUI

/// Shared controls keep an original post's interactions separate from the post quoting it.
struct PostActionBar: View {
  enum Mode { case interactive, preview }
  let post: PostRowModel
  var showsReply = true
  var identifierPrefix = ""
  var mode = Mode.interactive
  /// A preview shows its controls dimmed as disabled unless it stands in for the real post.
  var dimsPreview = true
  @Environment(\.readingServices.actionConfirmation) private var confirmation
  @Environment(\.locale) private var locale
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.postActions.compose) private var compose
  @Environment(\.postActions.interactions) private var interactions
  @Environment(\.postActions.exportPostImage) private var exportPostImage
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private func displayCount(_ count: Int) -> String {
    ReadingCountFormat.string(
      count, style: preferences?.countDisplay ?? .compact, locale: locale)
  }
  private var canInteract: Bool {
    post.id != nil && (mode == .preview || interactions?.available == true)
  }
  private func hasVisibleCount(for action: PostAction) -> Bool {
    (interactions?.count(action, of: post) ?? post.counts[action.count]) != nil
  }
  private var visibleActions: [TimelinePostAction] {
    let arrangement =
      preferences?.effectiveTimelineActionArrangement ?? TimelineActionArrangement.defaultValue
    return arrangement.visibleActions.filter { action in
      switch action {
      case .reply:
        showsReply
          && ((post.id != nil && (mode == .preview || compose != nil))
            || post.counts[.replies] != nil)
      case .repost: canInteract || hasVisibleCount(for: .repost)
      case .like: canInteract || hasVisibleCount(for: .like)
      case .bookmark: canInteract
      case .views: post.counts[.views] != nil
      case .share: post.canonicalLink != nil
      }
    }
  }
  /// Reply, repost, like, bookmark, views and share in the user's configured order.
  /// Without an interaction queue the counts are only shown.
  var body: some View {
    Group {
      if preferences?.countDisplay == .full {
        ViewThatFits(in: .horizontal) {
          actionLine
          VStack(alignment: .leading, spacing: 4) {
            ForEach(visibleActions, id: \.self) { action in
              actionView(for: action)
            }
          }
        }
      } else {
        ViewThatFits(in: .horizontal) {
          actionLine
          ScrollView(.horizontal) {
            HStack(spacing: 12) {
              ForEach(visibleActions, id: \.self) { action in
                actionView(for: action)
              }
            }
          }.scrollIndicators(.hidden)
        }
      }
    }
    .font(ReadingStyle.metadata).foregroundStyle(Self.actionColor)
    .disabled(mode == .preview && dimsPreview)
    .allowsHitTesting(mode != .preview)
  }
  /// Offered from the repost button itself, on a tap and on a long press alike, so the choice
  /// appears next to the finger rather than as an alert in the middle of the screen.
  private var repostChoices: [BoundedPostMenuItem] {
    var items: [BoundedPostMenuItem] = []
    if let interactions, interactions.available {
      if interactions.isUnknown(.repost, of: post) {
        // X never answered the last change: only a read-only check, never a second write.
        items.append(
          BoundedPostMenuItem(
            title: String(localized: "Check result"), image: "arrow.clockwise",
            subtitle: String(
              localized: "X didn't answer. Checking only reads X; nothing is sent again."),
            identifier: "repost-check-result",
            disabled: !interactions.canCheckResults || interactions.isChecking(.repost, of: post)
          ) { interactions.checkResult(.repost, of: post) })
      } else {
        let reposted = interactions.isOn(.repost, of: post)
        items.append(
          BoundedPostMenuItem(
            title: reposted ? String(localized: "Undo repost") : String(localized: "Repost"),
            image: "arrow.2.squarepath",
            disabled: interactions.isPending(.repost, of: post)
          ) { interactions.toggle(.repost, of: post) })
      }
    }
    if let compose, let id = post.id {
      items.append(
        BoundedPostMenuItem(title: String(localized: "Quote"), image: "quote.bubble") {
          compose.open(
            .quote(id),
            ComposeContext(
              author: post.author?.username, text: post.text.map { String($0.characters) }))
        })
    }
    return items
  }
  @ViewBuilder private func viewsAction(_ alignment: PostActionAlignment)
    -> some View
  {
    if let count = post.counts[.views] {
      actionLabel(count, systemImage: "chart.bar", alignment: alignment)
        .accessibilityIdentifier(identifierPrefix + "post-views")
    }
  }
  @ViewBuilder private func shareAction(_ alignment: PostActionAlignment)
    -> some View
  {
    if let url = post.canonicalLink {
      ShareLink(item: url) {
        Label("Share post", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
          .foregroundStyle(Self.iconColor)
          .frame(minWidth: 44, minHeight: 44, alignment: alignment.frameAlignment)
          .contentShape(Rectangle())
      }.buttonStyle(.plain)
        .contextMenu {
          if mode == .interactive {
            ShareLink(item: url) { Label("Share via…", systemImage: "square.and.arrow.up") }
            Button("Copy link", systemImage: "link") { ReadingClipboard.copy(url.absoluteString) }
            if let exportPostImage, post.available {
              Button("Share as Image", systemImage: "photo.on.rectangle.angled") {
                exportPostImage(post)
              }
              .accessibilityIdentifier(identifierPrefix + "post-share-image")
            }
          }
        }
        .accessibilityIdentifier(identifierPrefix + "post-share")
    }
  }
  /// Icons start on evenly spaced columns from the text's leading edge, and the last action
  /// ends on its trailing edge. A count that grows extends into its own column, so it never
  /// moves its neighbours.
  private var actionLine: some View {
    let actions = visibleActions
    return PostActionBarLayout {
      ForEach(Array(actions.enumerated()), id: \.element) { index, action in
        actionView(
          for: action,
          alignment: index == actions.count - 1 && actions.count > 1 ? .trailing : .leading)
      }
    }.font(ReadingStyle.metadata).foregroundStyle(Self.actionColor)
  }
  @ViewBuilder private func actionView(
    for action: TimelinePostAction, alignment: PostActionAlignment = .center
  ) -> some View {
    switch action {
    case .reply: replyAction(alignment)
    case .repost: repostAction(alignment)
    case .like: likeAction(alignment)
    case .bookmark: bookmarkAction(alignment)
    case .views: viewsAction(alignment)
    case .share: shareAction(alignment)
    }
  }
  @ViewBuilder private func replyAction(_ alignment: PostActionAlignment)
    -> some View
  {
    if showsReply {
      if let id = post.id, mode == .preview || compose != nil {
        Button {
          guard mode == .interactive else { return }
          compose?.open(
            .reply(id),
            ComposeContext(
              author: post.author?.username,
              text: post.text.map { String($0.characters) }))
        } label: {
          actionLabel(post.counts[.replies], systemImage: "bubble.left", alignment: alignment)
        }
        .buttonStyle(.plain).accessibilityIdentifier("reply")
        .accessibilityLabel(Text("Reply"))
        .accessibilityValue(post.counts[.replies].map(displayCount) ?? "")
      } else if let replies = post.counts[.replies] {
        actionLabel(replies, systemImage: "bubble.left", alignment: alignment)
      }
    }
  }
  private func repostAction(_ alignment: PostActionAlignment) -> some View {
    actionButton(
      .repost, systemImage: "arrow.2.squarepath", onImage: "arrow.2.squarepath", tint: .green,
      alignment: alignment)
  }
  private func likeAction(_ alignment: PostActionAlignment) -> some View {
    actionButton(
      .like, systemImage: "heart", onImage: "heart.fill", tint: .pink, alignment: alignment)
  }
  private func bookmarkAction(_ alignment: PostActionAlignment) -> some View {
    actionButton(
      .bookmark, systemImage: "bookmark", onImage: "bookmark.fill", tint: .blue, showsCount: false,
      alignment: alignment)
  }

  /// Counts stay readable at caption size in both appearances (about 8:1 light, 10:1 dark);
  /// the system's secondary gray is too light for them.
  static let actionColor = Color.primary.opacity(0.7)
  /// Icons that are off stay quieter than the counts beside them.
  static let iconColor = Color.secondary
  /// A change X never answered marks its icon until a check settles it.
  static let unknownTint = Color.orange

  /// A turned-on action tints only its icon, so the count keeps its contrast.
  /// The icon and the count keep their own frames; only the container reaches 44 pt, so the
  /// whole area is tappable while the count's contrast is judged on the count alone.
  /// A known zero is left out of sight; VoiceOver still reads it.
  private func actionLabel(
    _ count: Int?, systemImage: String, tint: Color? = nil,
    alignment: PostActionAlignment = .leading
  ) -> some View {
    HStack(spacing: 4) {
      Image(systemName: systemImage).font(.body).foregroundStyle(tint ?? Self.iconColor)
        .accessibilityHidden(true)
      if let count, count != 0 {
        Text(displayCount(count)).monospacedDigit()
          .contentTransition(.numericText(value: Double(count)))
      }
    }
    .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: count)
    .frame(minWidth: 44, minHeight: 44, alignment: alignment.frameAlignment)
    .contentShape(Rectangle())
  }

  /// A waiting change shows its new state and count at once (the control's status says X has
  /// not confirmed it yet); a refusal returns both to what X last confirmed. A selection differs
  /// in weight or fill as well as color, and a slow wait adds a mark to the symbol.
  @ViewBuilder private func actionButton(
    _ action: PostAction, systemImage: String, onImage: String, tint: Color,
    showsCount: Bool = true, alignment: PostActionAlignment = .center
  ) -> some View {
    let count =
      showsCount ? (interactions?.count(action, of: post) ?? post.counts[action.count]) : nil
    if post.id != nil, mode == .preview || interactions?.available == true {
      let pending = interactions?.isPending(action, of: post) == true
      let unknown = interactions?.isUnknown(action, of: post) == true
      let checking = interactions?.isChecking(action, of: post) == true
      let selected = interactions?.isOn(action, of: post) ?? post.viewer[action.field] ?? false
      let status: String? =
        pending
        ? String(localized: "Waiting for X to confirm")
        : unknown ? String(localized: "Result unknown") : nil
      let tintShown = unknown ? Self.unknownTint : selected ? tint : Self.iconColor
      Group {
        #if canImport(UIKit)
          BoundedPostButton(
            count: count.flatMap { $0 == 0 ? nil : displayCount($0) },
            image: selected ? onImage : systemImage,
            tint: tintShown,
            pending: pending || checking,
            selected: selected,
            identifier: identifierPrefix + "post-" + action.rawValue,
            name: actionName(action, selected: selected),
            contentAlignment: alignment,
            spokenCount: count.map(displayCount),
            status: status,
            // A repost opens its choice and a confirmed like waits for the answer; neither
            // taps before the reader has decided.
            pressFeedback: preferences?.haptics != false && action != .repost && !unknown
              && !(action == .like && preferences?.confirmLike == true),
            emphasized: selected,
            badge: unknown ? "questionmark.circle.fill" : nil,
            menu: action == .repost && mode == .interactive ? repostChoices : nil,
            action: {
              guard mode == .interactive, let interactions, action != .repost else { return }
              interactions.requestToggle(
                action, of: post, confirmation: confirmation,
                required: preferences?.confirmLike == true)
            }
          )
          .fixedSize().frame(minHeight: 44)
        #else
          let label = actionLabel(
            count, systemImage: selected ? onImage : systemImage,
            tint: tintShown == Self.iconColor ? nil : tintShown, alignment: alignment
          )
          .fontWeight(selected ? .bold : nil)
          .overlay(alignment: .topLeading) {
            if unknown || pending {
              Image(systemName: unknown ? "questionmark.circle.fill" : "ellipsis.circle.fill")
                .font(.caption2.bold()).foregroundStyle(tintShown).offset(x: 12, y: 6)
                .accessibilityHidden(true)
            }
          }
          .opacity(pending ? 0.6 : 1)
          if action == .repost {
            Menu {
              ForEach(Array(repostChoices.enumerated()), id: \.offset) { _, item in
                Button(item.title, systemImage: item.image, action: item.perform)
                  .disabled(item.disabled)
                  .accessibilityIdentifier(item.identifier ?? "")
              }
            } label: {
              label
            }
            .menuStyle(.button).buttonStyle(.plain)
            .accessibilityLabel(actionName(action, selected: selected))
            .accessibilityValue(
              [count.map(displayCount), status].compactMap { $0 }.joined(separator: ", ")
            )
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(pending || checking)
          } else {
            Button {
              guard mode == .interactive, let interactions else { return }
              interactions.requestToggle(
                action, of: post, confirmation: confirmation,
                required: preferences?.confirmLike == true)
            } label: {
              label
            }
            .buttonStyle(.plain)
            .accessibilityLabel(actionName(action, selected: selected))
            .accessibilityValue(
              [count.map(displayCount), status].compactMap { $0 }.joined(separator: ", ")
            )
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(pending || checking)
          }
        #endif
      }
      .accessibilityIdentifier(identifierPrefix + "post-" + action.rawValue)
    } else if let count {
      actionLabel(count, systemImage: systemImage, alignment: alignment)
    }
  }

  private func actionName(_ action: PostAction, selected: Bool) -> String {
    switch action {
    case .like: selected ? String(localized: "Unlike") : String(localized: "Like")
    case .repost:
      selected ? String(localized: "Undo repost or quote") : String(localized: "Repost or quote")
    case .bookmark:
      selected ? String(localized: "Remove bookmark") : String(localized: "Bookmark")
    }
  }

}

/// One choice of a post control's menu.
struct BoundedPostMenuItem {
  let title: String
  let image: String
  /// Gray text under the title, such as why the only choice is a check.
  var subtitle: String? = nil
  var identifier: String? = nil
  var disabled = false
  let perform: () -> Void
}

/// Where an action's icon and count sit inside a control wider than them.
nonisolated enum PostActionAlignment: Sendable {
  case leading, center, trailing
  var frameAlignment: Alignment {
    switch self {
    case .leading: .leading
    case .center: .center
    case .trailing: .trailing
    }
  }
}

/// Places the bar's actions on evenly spaced columns: each icon starts where its column starts,
/// and the last action ends at the trailing edge. A row too narrow for the actions at their
/// natural widths reports that width, so the bar's fallback layouts take over.
struct PostActionBarLayout: Layout {
  struct Cache {
    var last: CGFloat = 0
    /// Each action's natural size. Actions are measured unproposed, so one measurement serves
    /// every proposal until SwiftUI reports a change to the subviews.
    var sizes: [CGSize]?
  }
  nonisolated static let minimumGap: CGFloat = 8
  func makeCache(subviews: Subviews) -> Cache { Cache() }
  func updateCache(_ cache: inout Cache, subviews: Subviews) { cache.sizes = nil }
  private func sizes(_ subviews: Subviews, cache: inout Cache) -> [CGSize] {
    if let sizes = cache.sizes, sizes.count == subviews.count { return sizes }
    let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    cache.sizes = sizes
    return sizes
  }
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
    let sizes = sizes(subviews, cache: &cache)
    let natural =
      sizes.reduce(0) { $0 + $1.width } + Self.minimumGap * CGFloat(max(0, sizes.count - 1))
    let height = sizes.map(\.height).max() ?? 0
    guard let width = proposal.width, width.isFinite, width >= natural else {
      return CGSize(width: natural, height: height)
    }
    return CGSize(width: width, height: height)
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
  ) {
    let sizes = sizes(subviews, cache: &cache)
    guard let lastSize = sizes.last else { return }
    // The widest the last action has been keeps the columns still while its count changes.
    cache.last = max(cache.last, lastSize.width)
    let xs =
      Self.columns(sizes.map(\.width), width: bounds.width, last: cache.last)
      ?? Self.spread(sizes.map(\.width), width: bounds.width)
    for (index, subview) in subviews.enumerated() {
      subview.place(
        at: CGPoint(x: bounds.minX + xs[index], y: bounds.midY), anchor: .leading,
        proposal: ProposedViewSize(sizes[index]))
    }
  }
  /// Evenly spaced column starts, or nil when an action would reach the next column.
  nonisolated static func columns(_ widths: [CGFloat], width: CGFloat, last: CGFloat) -> [CGFloat]?
  {
    let count = widths.count
    guard count > 1 else { return widths.isEmpty ? [] : [0] }
    let step = max(0, width - max(last, widths[count - 1])) / CGFloat(count - 1)
    var xs = (0..<count - 1).map { step * CGFloat($0) }
    xs.append(width - widths[count - 1])
    for index in 0..<count - 1 where xs[index] + widths[index] + minimumGap > xs[index + 1] {
      return nil
    }
    return xs
  }
  /// The actions spread from edge to edge with equal gaps between them.
  nonisolated static func spread(_ widths: [CGFloat], width: CGFloat) -> [CGFloat] {
    let count = widths.count
    guard count > 1 else { return widths.isEmpty ? [] : [0] }
    let gap = max(minimumGap, (width - widths.reduce(0, +)) / CGFloat(count - 1))
    var x: CGFloat = 0
    return widths.map { width in
      defer { x += width + gap }
      return x
    }
  }
}
