import Foundation
import RoostDomain
import RoostIdentity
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
  /// The focused post's bar: its counts are on the stats line above, so the bar shows the
  /// actions as symbols alone, spread evenly across the width (`FocalActionBarLayout`). What
  /// can only be counted (views, or an action without an interaction queue) is not repeated.
  var focal = false
  @Environment(\.readingServices.actionConfirmation) private var confirmation
  @Environment(\.locale) private var locale
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.postActions.compose) private var compose
  @Environment(\.postActions.interactions) private var interactions
  @Environment(\.postActions.exportPostImage) private var exportPostImage
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.readingDisplay.typography) private var typography
  private func displayCount(_ count: Int) -> String {
    ReadingCountFormat.string(
      count, style: preferences?.countDisplay ?? .compact, locale: locale)
  }
  nonisolated enum ResolvedAction: Identifiable, Equatable, Sendable {
    case replyInteractive(id: PostIdentity, count: Int?)
    case replyCount(Int)
    case interactive(PostAction, count: Int?)
    case countOnly(PostAction, count: Int)
    case views(Int)
    case share(URL)

    var id: TimelinePostAction {
      switch self {
      case .replyInteractive, .replyCount: .reply
      case .interactive(let action, _), .countOnly(let action, _):
        switch action {
        case .repost: .repost
        case .like: .like
        case .bookmark: .bookmark
        }
      case .views: .views
      case .share: .share
      }
    }
  }

  /// Single UIKit-free action resolver shared by SwiftUI `PostActionBar` and the native UIKit bar.
  nonisolated static func resolveActions(
    for post: PostRowModel,
    arrangement: TimelineActionArrangement,
    showsReply: Bool = true,
    canCompose: Bool,
    canInteract: Bool,
    countForAction: (PostAction) -> Int?
  ) -> [ResolvedAction] {
    var actions: [ResolvedAction] = []
    actions.reserveCapacity(max(0, arrangement.order.count - arrangement.hidden.count))
    for action in arrangement.order where !arrangement.hidden.contains(action) {
      switch action {
      case .reply:
        guard showsReply else { continue }
        if let id = post.id, canCompose {
          actions.append(.replyInteractive(id: id, count: post.counts[.replies]))
        } else if let replies = post.counts[.replies] {
          actions.append(.replyCount(replies))
        }
      case .repost:
        let count = countForAction(.repost)
        if canInteract {
          actions.append(.interactive(.repost, count: count))
        } else if let count {
          actions.append(.countOnly(.repost, count: count))
        }
      case .like:
        let count = countForAction(.like)
        if canInteract {
          actions.append(.interactive(.like, count: count))
        } else if let count {
          actions.append(.countOnly(.like, count: count))
        }
      case .bookmark:
        if canInteract { actions.append(.interactive(.bookmark, count: nil)) }
      case .views:
        if let count = post.counts[.views] { actions.append(.views(count)) }
      case .share:
        if let url = post.canonicalLink { actions.append(.share(url)) }
      }
    }
    return actions
  }

  private var resolvedActions: [ResolvedAction] {
    let arrangement =
      preferences?.effectiveTimelineActionArrangement ?? TimelineActionArrangement.defaultValue
    let canInteract = post.id != nil && (mode == .preview || interactions?.available == true)
    let actions = Self.resolveActions(
      for: post,
      arrangement: arrangement,
      showsReply: showsReply,
      canCompose: mode == .preview || compose != nil,
      canInteract: canInteract,
      countForAction: { action in
        interactions?.count(action, of: post) ?? post.counts[action.count]
      })
    return focal ? Self.focalActions(actions) : actions
  }
  /// Whether the timeline bar writes the action's count beside its symbol. A bookmark ends the
  /// row without one (`PostActionBarGeometry.trails`), in a first pass and an update alike.
  nonisolated static func showsCount(_ action: PostAction) -> Bool { action != .bookmark }
  /// The focused post's bar keeps only what a tap does something with.
  nonisolated static func focalActions(_ actions: [ResolvedAction]) -> [ResolvedAction] {
    actions.filter {
      switch $0 {
      case .replyInteractive, .interactive, .share: true
      case .replyCount, .countOnly, .views: false
      }
    }
  }
  /// Reply, repost, like, bookmark, views and share in the user's configured order.
  /// Without an interaction queue the counts are only shown.
  var body: some View {
    let actions = resolvedActions
    Group {
      if focal {
        FocalActionBarLayout(
          glyphWidth: PostActionBarGeometry.iconSize(metadataSize: typography.metadataSize)
        ) {
          ForEach(actions) { action in actionView(for: action) }
        }
      } else if preferences?.countDisplay == .full {
        ViewThatFits(in: .horizontal) {
          actionLine(actions)
          VStack(alignment: .leading, spacing: 4) {
            ForEach(actions) { action in
              actionView(for: action)
            }
          }
        }
      } else {
        ViewThatFits(in: .horizontal) {
          actionLine(actions)
          ScrollView(.horizontal) {
            HStack(spacing: 12) {
              ForEach(actions) { action in
                actionView(for: action)
              }
            }
          }.scrollIndicators(.hidden)
        }
      }
    }
    .font(typography.metadata).foregroundStyle(Self.actionColor)
    .disabled(mode == .preview && dimsPreview)
    .allowsHitTesting(mode != .preview)
  }
  /// Offered from the repost button itself, on a tap and on a long press alike, so the choice
  /// appears next to the finger rather than as an alert in the middle of the screen.
  @MainActor static func repostChoices(
    for post: PostRowModel,
    interactions: PostInteractionsModel?,
    compose: ComposeOpener?
  ) -> [BoundedPostMenuItem] {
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
            disabled: interactions.isPending(.repost, of: post),
            toggles: true
          ) { interactions.toggle(.repost, of: post) })
      }
    }
    if let compose, let id = post.id {
      items.append(
        BoundedPostMenuItem(title: String(localized: "Quote"), image: "quote.bubble") {
          compose.open(
            .quote(id),
            ComposeContext(post))
        })
    }
    return items
  }
  private var repostChoices: [BoundedPostMenuItem] {
    Self.repostChoices(for: post, interactions: interactions, compose: compose)
  }
  private func shareAction(url: URL, alignment: PostActionAlignment) -> some View {
    ShareLink(item: url) {
      Label("Share post", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
        .font(iconFont).foregroundStyle(Self.iconColor)
        .frame(
          minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap,
          alignment: alignment.frameAlignment
        )
        .contentShape(Rectangle())
    }.buttonStyle(.plain)
      .readingContextMenu {
        if mode == .interactive {
          ShareLink(item: url) { Label("Share via…", systemImage: "square.and.arrow.up") }
          Button("Copy link", systemImage: "link") { ReadingClipboard.copy(url.absoluteString) }
          if let exportPostImage, post.available {
            Button("Share as image", systemImage: "photo.on.rectangle.angled") {
              exportPostImage(post)
            }
            .accessibilityIdentifier(identifierPrefix + "post-share-image")
          }
        }
      }
      .accessibilityIdentifier(identifierPrefix + "post-share")
  }
  private var iconFont: Font {
    .system(
      size: PostActionBarGeometry.iconSize(metadataSize: typography.metadataSize),
      weight: PostActionBarGeometry.iconWeight)
  }
  /// Counted actions start on columns a fixed pitch apart from the text's leading edge; bookmark
  /// and share end on its trailing edge (`PostActionBarGeometry.positions`). A count that grows
  /// extends into its own column, so it never moves its neighbours.
  private func actionLine(_ actions: [ResolvedAction]) -> some View {
    PostActionBarLayout(pitch: PostActionBarGeometry.pitch(metadataSize: typography.metadataSize)) {
      ForEach(actions) { action in
        let trails = PostActionBarGeometry.trails(action.id)
        actionView(for: action, alignment: trails ? .trailing : .leading)
          .layoutValue(key: PostActionBarTrailingKey.self, value: trails)
      }
    }
  }
  /// Wraps each resolved action in a concrete container so `ForEach` always sees one static
  /// child view per element across the primary and fallback layouts.
  private func actionView(
    for action: ResolvedAction, alignment: PostActionAlignment = .center
  ) -> some View {
    ZStack(alignment: alignment.frameAlignment) {
      switch action {
      case .replyInteractive(let id, let count):
        replyButton(id: id, count: count, alignment: alignment)
      case .replyCount(let count):
        actionLabel(count, systemImage: "bubble.left", alignment: alignment)
      case .interactive(let postAction, let count):
        interactiveActionButton(postAction, count: count, alignment: alignment)
      case .countOnly(let postAction, let count):
        actionLabel(count, systemImage: Self.systemImage(for: postAction), alignment: alignment)
      case .views(let count):
        actionLabel(count, systemImage: "chart.bar", alignment: alignment)
          .accessibilityIdentifier(identifierPrefix + "post-views")
      case .share(let url):
        shareAction(url: url, alignment: alignment)
      }
    }
  }
  private func replyButton(
    id: PostIdentity, count: Int?, alignment: PostActionAlignment
  ) -> some View {
    Button {
      guard mode == .interactive else { return }
      compose?.open(
        .reply(id),
        ComposeContext(post))
    } label: {
      actionLabel(focal ? nil : count, systemImage: "bubble.left", alignment: alignment)
    }
    .buttonStyle(.plain).accessibilityIdentifier("reply")
    .accessibilityLabel(Text("Reply"))
    .accessibilityValue(count.map(displayCount) ?? "")
  }
  nonisolated static func systemImage(for action: PostAction) -> String {
    switch action {
    case .repost: "arrow.2.squarepath"
    case .like: "heart"
    case .bookmark: "bookmark"
    }
  }
  nonisolated static func onImage(for action: PostAction) -> String {
    switch action {
    case .repost: "arrow.2.squarepath"
    case .like: "heart.fill"
    case .bookmark: "bookmark.fill"
    }
  }
  static func tint(for action: PostAction) -> Color {
    switch action {
    case .repost: .green
    case .like: .pink
    case .bookmark: .blue
    }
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
      Image(systemName: systemImage).font(iconFont)
        .foregroundStyle(tint ?? Self.iconColor)
        .accessibilityHidden(true)
      if let count, count != 0 {
        Text(displayCount(count)).monospacedDigit()
          .contentTransition(.numericText(value: Double(count)))
      }
    }
    .animation(ReadingStyle.motion(reduced: reduceMotion), value: count)
    .frame(
      minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap,
      alignment: alignment.frameAlignment
    )
    .contentShape(Rectangle())
  }

  /// A waiting change shows its new state and count at once (the control's status says X has
  /// not confirmed it yet); a refusal returns both to what X last confirmed. A selection differs
  /// in weight or fill as well as color, and a slow wait adds a mark to the symbol.
  private func interactiveActionButton(
    _ action: PostAction, count: Int?, alignment: PostActionAlignment
  ) -> some View {
    let systemImage = Self.systemImage(for: action)
    let onImage = Self.onImage(for: action)
    let tint = Self.tint(for: action)
    let pending = interactions?.isPending(action, of: post) == true
    let unknown = interactions?.isUnknown(action, of: post) == true
    let checking = interactions?.isChecking(action, of: post) == true
    let selected = interactions?.isOn(action, of: post) ?? post.viewer[action.field] ?? false
    let status: String? =
      pending
      ? String(localized: "Waiting for X to confirm")
      : unknown ? String(localized: "Result unknown") : nil
    let tintShown = unknown ? Self.unknownTint : selected ? tint : Self.iconColor
    return Group {
      #if canImport(UIKit)
        BoundedPostButton(
          // The focused post says its counts on the stats line; VoiceOver still hears them.
          count: focal ? nil : count.flatMap { $0 == 0 ? nil : displayCount($0) },
          image: selected ? onImage : systemImage,
          tint: tintShown,
          pending: pending || checking,
          selected: selected,
          identifier: identifierPrefix + "post-" + action.rawValue,
          name: actionName(action, selected: selected),
          contentAlignment: alignment,
          titleSize: typography.metadataSize,
          spokenCount: count.map(displayCount),
          status: status,
          // A repost taps when its choice is made and a confirmed like waits for the answer;
          // neither taps before the reader has decided.
          pressFeedback: preferences?.haptics != false && !unknown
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
        .fixedSize().frame(minHeight: ReadingStyle.minimumTap)
      #else
        let label = actionLabel(
          focal ? nil : count, systemImage: selected ? onImage : systemImage,
          tint: tintShown == Self.iconColor ? nil : tintShown, alignment: alignment
        )
        .fontWeight(selected ? .bold : nil)
        .overlay(alignment: .topLeading) {
          if unknown {
            Image(systemName: "questionmark.circle.fill")
              .font(.caption2.bold()).foregroundStyle(tintShown).offset(x: 12, y: 6)
              .accessibilityHidden(true)
          }
        }
        .opacity(pending ? 0.6 : 1)
        if action == .repost {
          let choices = repostChoices
          ReadingMenu {
            ForEach(choices.indices, id: \.self) { index in
              let item = choices[index]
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
  }

  nonisolated static func actionName(_ action: PostAction, selected: Bool) -> String {
    switch action {
    case .like: selected ? String(localized: "Unlike") : String(localized: "Like")
    case .repost:
      selected ? String(localized: "Undo repost or quote") : String(localized: "Repost or quote")
    case .bookmark:
      selected ? String(localized: "Remove bookmark") : String(localized: "Bookmark")
    }
  }
  private func actionName(_ action: PostAction, selected: Bool) -> String {
    Self.actionName(action, selected: selected)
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
  /// The choice turns something on or off (repost, undo repost): it taps as a switch does.
  var toggles = false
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

/// Whether an action ends the bar at its trailing edge (`PostActionBarGeometry.trails`).
nonisolated struct PostActionBarTrailingKey: LayoutValueKey {
  static let defaultValue = false
}

/// Places the bar's actions as the native bar does (`PostActionBarGeometry.positions`): counted
/// actions a fixed pitch apart from the leading edge, bookmark and share at the trailing edge. A
/// row too narrow for the actions at their natural widths reports that width, so the bar's
/// fallback layouts take over.
struct PostActionBarLayout: Layout {
  let pitch: CGFloat
  struct Cache {
    /// Each action's natural size. Actions are measured unproposed, so one measurement serves
    /// every proposal until SwiftUI reports a change to the subviews.
    var sizes: [CGSize]?
  }
  nonisolated static let minimumGap: CGFloat = PostActionBarGeometry.minimumGap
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
    let height = sizes.reduce(CGFloat.zero) { max($0, $1.height) }
    guard let width = proposal.width, width.isFinite, width >= natural else {
      return CGSize(width: natural, height: height)
    }
    return CGSize(width: width, height: height)
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
  ) {
    let sizes = sizes(subviews, cache: &cache)
    let widths = sizes.map(\.width)
    let xs =
      PostActionBarGeometry.positions(
        widths, trailing: subviews.map { $0[PostActionBarTrailingKey.self] },
        width: bounds.width, pitch: pitch)
      ?? Self.packed(widths)
    for (index, subview) in subviews.enumerated() {
      subview.place(
        at: CGPoint(x: bounds.minX + xs[index], y: bounds.midY), anchor: .leading,
        proposal: ProposedViewSize(sizes[index]))
    }
  }
  /// Side by side at the minimum gap, for a proposal narrower than the bar (the bar's own
  /// fallbacks replace it before it is shown).
  nonisolated static func packed(_ widths: [CGFloat]) -> [CGFloat] {
    var x: CGFloat = 0
    return widths.map { width in
      defer { x += width + minimumGap }
      return x
    }
  }
}

/// The focused post's actions as symbols alone, their centres evenly spaced from the text's
/// leading edge to its trailing edge (`PostActionBarGeometry.focalCenters`). Each 44 pt target
/// is centred on its symbol, so the first and last reach a little into the page's margins.
struct FocalActionBarLayout: Layout {
  let glyphWidth: CGFloat
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    let height = sizes.reduce(CGFloat.zero) { max($0, $1.height) }
    let natural = sizes.reduce(CGFloat.zero) { $0 + $1.width }
    guard let width = proposal.width, width.isFinite else {
      return CGSize(width: natural, height: height)
    }
    return CGSize(width: width, height: height)
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let centers = PostActionBarGeometry.focalCenters(
      count: subviews.count, width: bounds.width, glyphWidth: glyphWidth)
    for (index, subview) in subviews.enumerated() {
      subview.place(
        at: CGPoint(x: bounds.minX + centers[index], y: bounds.midY), anchor: .center,
        proposal: .unspecified)
    }
  }
}
