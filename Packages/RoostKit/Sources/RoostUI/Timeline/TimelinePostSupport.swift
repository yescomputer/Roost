import Foundation
public import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

enum PostTranslationState: Equatable {
  case idle, translating
  case translated(RoostDomain.Translation)
  case unavailable, failed

  /// The translation to show under a post whose displayed text has `textRevision`. The same
  /// post can change its text while keeping its identity (MODEL-07); a translation of the
  /// earlier text is then not shown.
  func visibleTranslation(for textRevision: String?) -> RoostDomain.Translation? {
    guard case .translated(let result) = self, let textRevision, result.applies(to: textRevision)
    else { return nil }
    return result
  }
  /// Whether the post shows something about a translation that Hide would take away.
  func isShowing(for textRevision: String?) -> Bool {
    switch self {
    case .idle: false
    case .translated: visibleTranslation(for: textRevision) != nil
    case .translating, .unavailable, .failed: true
    }
  }
}

/// Visibility, exposure and scene state change on every scroll and tab switch. Reading them
/// here instead of in the post keeps those changes from rebuilding the whole post.
struct PostTranslationLifecycle: ViewModifier {
  private struct ModelTarget: Equatable {
    let model: PostTranslationModel
    let pageOwned: Bool
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.model === rhs.model && lhs.pageOwned == rhs.pageOwned
    }
  }
  private struct LifecycleKey: Equatable {
    let modelID: ObjectIdentifier
    let input: PostTranslationInput
  }
  private struct AttemptKey: Equatable {
    let modelID: ObjectIdentifier
    let attempt: PostTranslationAttempt?
  }

  let translation: PostTranslationModel
  let input: PostTranslationInput
  let previewOnly: Bool
  let pageOwned: Bool
  var enabled = true
  @State private var visible = false
  @Environment(\.timelineExposureEnabled) private var exposureEnabled
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.readingServices.postTranslator) private var translator
  private var current: PostTranslationInput {
    PostTranslationInput(
      request: input.request, embedded: input.embedded, automatic: input.automatic,
      eligible: input.eligible,
      active: input.active && visible && exposureEnabled && scenePhase == .active,
      pendingLanguageCheck: input.pendingLanguageCheck)
  }
  func body(content: Content) -> some View {
    if enabled {
      let modelID = ObjectIdentifier(translation)
      let lifecycleKey = LifecycleKey(modelID: modelID, input: current)
      content
        .modifier(
          TimelineCellVisibilityModifier(
            threshold: .tenth,
            onVisibilityChange: { visible = $0 },
            onImmediateOffscreen: {
              visible = false
              if !pageOwned { translation.suspend() }
            })
        )
        .onChange(of: ModelTarget(model: translation, pageOwned: pageOwned)) { old, new in
          if old.model !== new.model, !old.pageOwned { old.model.suspend() }
        }
        .onChange(of: lifecycleKey, initial: true) {
          if previewOnly || !translation.adoptReadyTranslation(current, translator: translator) {
            translation.update(current)
          }
        }
        .task(id: lifecycleKey) {
          await translation.runAutomaticLifecycle(for: current)
        }
        .task(id: AttemptKey(modelID: modelID, attempt: translation.attempt)) {
          if !previewOnly, !pageOwned { await translation.run(using: translator) }
        }
        .onDisappear { if !pageOwned { translation.suspend() } }
    } else {
      content
    }
  }
}

/// One press of Translate or Retry; a retry of the same post is a new attempt.
struct DeletePostAction {
  /// True once X confirmed the deletion.
  let perform: @MainActor (PostRowModel) async -> Bool
}

struct PostTranslationAttempt: Equatable {
  let id = UUID()
  let request: PostTranslationRequest
  let automatic: Bool
  var forceRefresh = false
}

extension EnvironmentValues {
  /// X's own translation (D9); nil where no account can ask X.
  /// The account's likes, reposts and bookmarks; nil where the page cannot change them.
  /// Deletes the account's own post; nil where the account cannot.
  /// Follows and unfollows other accounts; nil where the account cannot.
}

/// The name, its badge and the handle on one line, as X heads a post and a quoted post. The
/// badge always shows and the name keeps its room before the handle, which shows whole or not at
/// all: a sliver of a handle reads as noise. The native header draws the same rules.
struct PostAuthorNameLine: View {
  let name: String
  let verified: Bool
  let handle: String?
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    // Each part carries its own leading gap, so a handle left out leaves no gap behind.
    let gap = PostRowMetrics.headerNameBadgeSpacing
    HStack(alignment: .firstTextBaseline, spacing: 0) {
      Text(verbatim: name).font(typography.name).foregroundStyle(.primary)
        .lineLimit(1).layoutPriority(1)
      if verified {
        Text(Image(systemName: "checkmark.seal.fill")).font(typography.caption)
          .foregroundStyle(ReadingStyle.verifiedBadge)
          .fixedSize().padding(.leading, gap).accessibilityIdentifier("author-verified-badge")
      }
      if let handle {
        ViewThatFits(in: .horizontal) {
          Text(verbatim: "@\(handle)").font(typography.metadata).foregroundStyle(.secondary)
            .lineLimit(1).fixedSize().padding(.leading, gap)
          Color.clear.frame(width: 0, height: 0)
        }
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(verbatim: handle.map { "\(name), @\($0)" } ?? name))
  }
}

/// " · 2h" after an author line: it never truncates, so the handle gives way first.
struct PostTimeSuffix: View {
  let date: Date
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: PostRowMetrics.headerNameBadgeSpacing) {
      Text(verbatim: "·").accessibilityHidden(true)
      ReadingDate(date: date)
    }
    .font(typography.metadata).foregroundStyle(.secondary)
    .lineLimit(1).fixedSize()
  }
}

/// What puts a post in this list, above its header, as X writes it ("Pinned", "Name reposted"):
/// the symbol right-aligned in the avatar column and the text on the name's leading edge, at the
/// metadata step. Its line reaches `PostRowMetrics.socialContextMinHeight` by hanging into the
/// row's top margin and the spacing below, so it sets only about its text's height. The native
/// cell draws the same line (`NativeSocialContextControl`).
struct PostSocialContextLabel: View {
  let title: Text
  let systemImage: String
  @Environment(\.readingDisplay) private var display
  @Environment(\.dynamicTypeSize) private var dynamicType

  var body: some View {
    let layout = ReadingLayout(display.density)
    let overhang = PostRowMetrics.socialContextOverhang(density: display.density)
    let stacked = dynamicType.isAccessibilitySize
    HStack(spacing: stacked ? ReadingStyle.inlineGap : layout.columnSpacing) {
      Image(systemName: systemImage)
        .frame(width: stacked ? nil : ReadingStyle.avatar, alignment: .trailing)
        .accessibilityHidden(true)
      title.lineLimit(stacked ? nil : 1)
    }
    .font(display.typography.metadata.weight(.medium)).foregroundStyle(.secondary)
    .frame(
      maxWidth: .infinity, minHeight: PostRowMetrics.socialContextMinHeight, alignment: .leading
    )
    .contentShape(Rectangle())
    .padding(.top, stacked ? 0 : -overhang.top)
    .padding(.bottom, stacked ? 0 : -overhang.bottom)
  }
}

/// Read-only content labels on a post row or detail. Detection is not shown as the author's
/// declaration, and an unknown declaration never becomes a paid-promotion claim.
struct PostDisclosureLabels: View {
  let disclosure: ContentDisclosure
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    if let ai = disclosure.aiLabel {
      Label(
        ai == .declaredByAuthor
          ? String(localized: "Made with AI") : String(localized: "AI-generated content"),
        systemImage: "sparkles"
      )
      .labelStyle(.readingInline).font(typography.metadata).foregroundStyle(.secondary)
      .accessibilityIdentifier(
        ai == .declaredByAuthor
          ? "post-disclosure-ai"
          : ai == .detected ? "post-disclosure-ai-detected" : "post-disclosure-ai-unspecified")
    }
    if disclosure.paidPromotion {
      Label("Paid partnership", systemImage: "dollarsign.circle").labelStyle(.readingInline)
        .font(typography.metadata).foregroundStyle(.secondary)
        .accessibilityIdentifier("post-disclosure-paid")
    }
  }
}

/// The default mask for a post whose media carries a confirmed content warning. It hides only
/// the media; the author, text, declarations and owner menu stay available. It takes the media's
/// place with the media's corner and hairline, so revealing it does not change the outline.
struct PostMediaWarningMask: View {
  let warning: PostMediaWarning
  let show: () -> Void
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      Label(
        warning.title ?? String(localized: "Content warning"),
        systemImage: "eye.slash"
      ).labelStyle(.readingInline).font(typography.name)
        .accessibilityIdentifier("post-media-warning")
      if let text = warning.text {
        Text(text).font(typography.secondary).foregroundStyle(.secondary)
      }
      PostRevealButton(identifier: "post-media-warning-show", action: show)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(ReadingStyle.cardInset)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
    .hairline(cornerRadius: ReadingStyle.mediaRadius)
  }
}

/// "Show" for something a post row keeps hidden until asked (masked media, a filtered post):
/// an accent link at the name's size across a 44 pt target, as the native mask draws it.
struct PostRevealButton: View {
  let identifier: String
  let action: () -> Void
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    ReadingActionButton(
      title: String(localized: "Show"), identifier: identifier, titleSize: typography.nameSize,
      action: action)
  }
}

/// A post, quoted post or item X could not show: one quiet line with the same symbol wherever
/// it stands in for content.
struct PostUnavailableLabel: View {
  let title: LocalizedStringKey
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    Label(title, systemImage: "text.badge.xmark").labelStyle(.readingInline)
      .font(typography.secondary).foregroundStyle(.secondary)
  }
}

/// Read-only attribution a media entry declares: the people the author tagged and the post a
/// Post Video attachment came from. Each opens the identity the response named.
struct MediaAttributionLine: View {
  let media: Media
  @Environment(\.openRoute) private var openRoute
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    if (media.taggedUsers?.isEmpty == false) || media.sourceVideo != nil {
      // Small lines whose 44 pt targets hang above and below them instead of setting their
      // height; tagged names wrap as a flow rather than one name per row.
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        if let people = media.taggedUsers, !people.isEmpty {
          FlowLayout(
            spacing: ReadingStyle.columnSpacing, lineSpacing: ReadingStyle.componentSpacing
          ) {
            tagTitle
            taggedPeople(people)
          }.font(typography.caption).foregroundStyle(.secondary)
        }
        if let source = media.sourceVideo {
          Button {
            openRoute?.open(.post(source.post))
          } label: {
            HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.inlineGap) {
              Image(systemName: "video")
              if let username = source.username {
                Text("Video from")
                Text("@" + username)
              } else {
                Text("Video from another post")
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overhangingTarget()
          }
          .buttonStyle(.plain).font(typography.caption).foregroundStyle(.secondary)
          .accessibilityIdentifier("post-media-source-" + source.post.postID)
        }
      }
      // Flush with the post text. With the 4 pt above it, the first line's target stops at the
      // media's edge.
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.top, 9)
    }
  }

  private var tagTitle: some View {
    Label {
      Text("with").accessibilityIdentifier("post-media-tags")
    } icon: {
      Image(systemName: "person.crop.circle")
    }
    .labelStyle(.readingInline)
  }

  private func taggedPeople(_ people: [MediaTaggedUser]) -> some View {
    ForEach(people) { person in
      Button {
        openRoute?.open(.user(.id(person.user)))
      } label: {
        Text("@" + person.username).fixedSize().overhangingTarget()
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("post-media-tagged-" + person.user.userID)
    }
  }
}

struct PostStage<Content: View>: View {
  @ViewBuilder let content: () -> Content
  var body: some View { content() }
}

nonisolated extension PostRowModel {
  /// The single media-access decision used by every display, open, save, share, export,
  /// gallery and prefetch entry. A warning is masked until this browsing view reveals it.
  public func mediaAccess(settings: SensitiveMediaSettings? = nil, revealed: Bool = false)
    -> MediaAccess
  {
    restrictions?.mediaAccess(settings: settings, revealed: revealed)
      ?? MediaAccess(
        warning: mediaWarning, isRevealed: revealed, available: available,
        possiblySensitive: possiblySensitive, settings: settings)
  }
}

/// A post's displayed text with its script, as `PostRowModel.readingBody` keeps it.
nonisolated struct ReadingBody: Sendable, Equatable {
  let text: AttributedString
  let script: TextScript
  init(text: AttributedString, script: TextScript) {
    self.text = text
    self.script = script
  }
  /// Keep the original text for copying and use the reply boundary only for reading.
  init(reading text: AttributedString, of post: PostRowModel) {
    let shown = Self.strippingReplyRecipients(text, of: post)
    self.init(text: shown, script: TextScript(shown))
  }
  private static func strippingReplyRecipients(_ text: AttributedString, of post: PostRowModel)
    -> AttributedString
  {
    guard post.replyTo != nil else { return text }
    if let prefix = post.textDocument?.replyPrefix {
      guard !prefix.isEmpty, text.characters.starts(with: prefix) else { return text }
      let start = text.characters.index(text.startIndex, offsetBy: prefix.count)
      return AttributedString(text[start...])
    }
    // Without a display range, only the direct recipient is known.
    guard let handle = post.replyHandle else { return text }
    let prefix = "@" + handle
    let characters = String(text.characters)
    guard characters.hasPrefix(prefix),
      characters.dropFirst(prefix.count).first?.isWhitespace == true
    else { return text }
    let count =
      prefix.count + characters.dropFirst(prefix.count).prefix(while: \.isWhitespace).count
    let start = text.characters.index(text.startIndex, offsetBy: count)
    return AttributedString(text[start...])
  }
}

/// Direction and script of a post's text, read once per row value instead of on each body pass.
nonisolated struct TextScript: Sendable, Equatable {
  /// The first strong letter reads right to left.
  let rightToLeft: Bool
  /// Han, kana or Hangul make up enough of the first letters to set the text more loosely.
  let cjk: Bool
  init(_ text: AttributedString) {
    rightToLeft = ParagraphDirection.firstStrong(in: text.unicodeScalars) == .rightToLeft
    cjk = ReadingLineHeight.isCJKDominant(String(text.characters.prefix(400)))
  }
}

/// Horizontal multi-image carousel whose selected media item lives in `TimelineRowStateStore`
/// (with local fallback for previews), isolating carousel scroll updates from the rest of the row
/// and restoring a saved selection once the horizontal scroll view has laid out its items.
struct PostMediaCarousel<Cell: View>: View {
  let media: [Media]
  let rowState: TimelineRowStateStore?
  let stateKey: TimelineRowStateKey?
  /// Between items: the reading density's column spacing, as the native carousel uses.
  let spacing: CGFloat
  let aspectRatio: (Media) -> CGFloat
  let itemWidth: (CGFloat) -> CGFloat
  @ViewBuilder let cell: (Media, CGFloat, Bool) -> Cell

  @State private var localSelectedMedia: MediaIdentity?
  @State private var scrollPosition = ScrollPosition(idType: MediaIdentity.self)
  /// Saved selection waiting to be applied after the scroll view finishes its initial layout so
  /// the first `x = 0` layout pass cannot clobber a restored position back to item 0.
  @State private var pendingRestoreTarget: MediaIdentity?
  @State private var layoutReady = false

  init(
    media: [Media],
    rowState: TimelineRowStateStore?,
    stateKey: TimelineRowStateKey?,
    spacing: CGFloat,
    aspectRatio: @escaping (Media) -> CGFloat,
    itemWidth: @escaping (CGFloat) -> CGFloat,
    @ViewBuilder cell: @escaping (Media, CGFloat, Bool) -> Cell
  ) {
    self.media = media
    self.rowState = rowState
    self.stateKey = stateKey
    self.spacing = spacing
    self.aspectRatio = aspectRatio
    self.itemWidth = itemWidth
    self.cell = cell
    let initial = stateKey.flatMap { rowState?.existingSelectedMedia(for: $0) }
    let restorable = initial.flatMap { id in
      media.contains { $0.id == id } && id != media.first?.id ? id : nil
    }
    _pendingRestoreTarget = State(initialValue: restorable)
  }

  private var selectedMedia: MediaIdentity? {
    if let rowState, let stateKey {
      return rowState.selectedMedia(for: stateKey)
    }
    return localSelectedMedia
  }

  private func setSelectedMedia(_ value: MediaIdentity?) {
    if let rowState, let stateKey {
      rowState.setSelectedMedia(value, for: stateKey)
    } else {
      localSelectedMedia = value
    }
  }

  private func scrollToTarget(_ target: MediaIdentity?, proxy: ScrollViewProxy) {
    let resolved =
      target.flatMap { id in media.contains { $0.id == id } ? id : nil } ?? media.first?.id
    guard let resolved else { return }
    if scrollPosition.viewID(type: MediaIdentity.self) != resolved {
      scrollPosition.scrollTo(id: resolved, anchor: .leading)
      proxy.scrollTo(resolved, anchor: .leading)
    }
  }

  var body: some View {
    let current = selectedMedia
    let activeID = current ?? media.first?.id
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        HStack(alignment: .top, spacing: spacing) {
          ForEach(media) { item in
            let ratio = aspectRatio(item)
            cell(item, ratio, item.id == activeID)
              .frame(width: itemWidth(ratio))
              .id(item.id)
          }
        }.scrollTargetLayout()
      }.scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
        .scrollPosition($scrollPosition, anchor: .leading)
        .accessibilityIdentifier("post-media-carousel")
        .onScrollPhaseChange { _, phase in
          if phase == .interacting || phase == .decelerating {
            pendingRestoreTarget = nil
          }
        }
        .onGeometryChange(for: Bool.self, of: { $0.size.width > 0 }) { _, ready in
          guard ready else { return }
          layoutReady = true
          if let target = pendingRestoreTarget ?? current, target != media.first?.id {
            scrollToTarget(target, proxy: proxy)
          }
        }
        .onChange(of: scrollPosition.viewID(type: MediaIdentity.self)) { _, next in
          if let pending = pendingRestoreTarget {
            if next == pending { pendingRestoreTarget = nil }
            return
          }
          if next != selectedMedia { setSelectedMedia(next) }
        }
        .onChange(of: current) { _, next in
          guard layoutReady else {
            pendingRestoreTarget = next
            return
          }
          pendingRestoreTarget = next
          scrollToTarget(next, proxy: proxy)
          if scrollPosition.viewID(type: MediaIdentity.self) == (next ?? media.first?.id) {
            pendingRestoreTarget = nil
          }
        }
        .onChange(of: stateKey) { _, _ in
          let next = selectedMedia
          pendingRestoreTarget = next
          if layoutReady { scrollToTarget(next, proxy: proxy) }
        }
    }
    // The position sits at the leading corner of the current item, which snaps there; the
    // trailing corners belong to an image's Retry and the ALT button.
    .overlay(alignment: .topLeading) {
      let position = MediaPositionBadge(
        index: media.firstIndex { $0.id == current } ?? 0, count: media.count)
      Text(verbatim: position.text).mediaBadgeLabel()
        .accessibilityLabel(Text(verbatim: position.accessibilityLabel))
        .padding(MediaBadgeMetrics.inset)
        .allowsHitTesting(false).accessibilityIdentifier("post-media-position")
    }
  }
}
