import Foundation
import Observation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

/// Stable reference box holding presentation triggers raised from `TimelinePostMenuContent` back
/// to its owning `TimelinePostView`, so the menu view keeps value-equatable inputs without closure
/// or binding churn.
@MainActor @Observable final class TimelinePostMenuState: Equatable, LazyStateInitializable {
  var quickSave: MediaSavePresentation?
  var showsAnalytics = false
  var confirmingDelete = false

  nonisolated static func == (lhs: TimelinePostMenuState, rhs: TimelinePostMenuState) -> Bool {
    lhs === rhs
  }
}

/// Shared menu items for a post's header `Menu` and long-press `.contextMenu`.
/// Extracting this as an `Equatable` view lets SwiftUI skip menu body evaluation when the parent
/// `TimelinePostView` re-renders for unrelated layout or scroll measurements.
struct TimelinePostMenuContent: View, Equatable {
  let post: PostRowModel
  let expanded: Bool
  let previewOnly: Bool
  let recommendationFeedback: PostRecommendationFeedback?
  let shownTranslation: RoostDomain.Translation?
  let copyableFocalTranslation: String?
  let canTranslate: Bool
  let translation: PostTranslationModel
  let menuState: TimelinePostMenuState

  @Environment(\.readingServices) private var services
  @Environment(\.postActions) private var actions
  @Environment(\.postContext.focalPostTranslation) private var focalTranslation
  @Environment(\.postContext.managedConversationRoot) private var managedConversationRoot
  @Environment(\.openRoute) private var openRoute

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.post == rhs.post
      && lhs.expanded == rhs.expanded
      && lhs.previewOnly == rhs.previewOnly
      && lhs.recommendationFeedback == rhs.recommendationFeedback
      && lhs.shownTranslation == rhs.shownTranslation
      && lhs.copyableFocalTranslation == rhs.copyableFocalTranslation
      && lhs.canTranslate == rhs.canTranslate
      && lhs.translation === rhs.translation
      && lhs.menuState === rhs.menuState
  }

  private var isOwnPost: Bool { post.author?.id.userID == post.owner.id.userID }
  private var exportPostImage: PostImageExportAction? { actions.exportPostImage }
  private var compose: ComposeOpener? { actions.compose }
  private var deletePost: DeletePostAction? { actions.deletePost }
  private var editHistoryAvailable: Bool { actions.editHistoryAvailable }
  private var postInteractionDirectories: Set<PostInteractionDirectory> {
    actions.interactionDirectories
  }
  private var mediaSaver: MediaSaver? { services.mediaSaver }
  private var mediaSaveFeedback: MediaSaveFeedback? { actions.mediaSaveFeedback }
  private var mediaOperations: MediaOperations? { services.mediaOperations }
  private var nativeActions: PostActionsModel? { actions.native }
  private var sensitiveSettings: SensitiveMediaSettingsModel? { services.sensitiveMediaSettings }
  private var postManagementPresentation: PostManagementPresentation? {
    actions.managementPresentation
  }
  private var hiddenReplyPresentation: HiddenReplyPresentation? { actions.hiddenReplyPresentation }
  private var postReportPresentation: PostReportPresentation? { actions.reportPresentation }
  #if canImport(UIKit)
    private var browser: BrowserOpener? { actions.browserOpener }
  #endif

  private var composeContext: ComposeContext {
    ComposeContext(author: post.author?.username, text: post.text.map { String($0.characters) })
  }

  private var exportTranslation: PostImageTranslation? {
    guard let shown = shownTranslation, !shown.text.isEmpty else { return nil }
    return PostImageTranslation(
      text: shown.text, sourceLanguage: shown.detectedSource,
      providerName: shown.provider == RoostDomain.Translation.xProvider
        ? nil : (shown.providerDisplayName ?? shown.provider))
  }

  /// Post Video was observed on another account's public video post. It needs exactly that
  /// one video, an allowed media decision, and the author's username for the source address;
  /// an unstated or restricted case is closed rather than guessed.
  private var postVideoSource: DraftVideoSource? {
    // A protected author's video is not offered: the response must have stated that the author
    // is not protected, and an unstated value keeps the entry closed.
    guard !isOwnPost, post.available, !post.readOnlyHistory, let id = post.id,
      let author = post.author, let username = author.username, author.protected == false,
      post.media.count == 1, let media = post.media.first, media.kind == .video,
      media.sourceVideo == nil,
      post.mediaAccess(settings: sensitiveSettings?.settings(for: post.owner), revealed: false)
        .isAllowed
    else { return nil }
    return DraftVideoSource(post: id, author: author.id, username: username)
  }

  private var hasInteractionDirectories: Bool {
    post.available && !post.readOnlyHistory && post.id != nil
      && (postInteractionDirectories.contains(.quotes)
        || postInteractionDirectories.contains(.reposts)
        || (isOwnPost && postInteractionDirectories.contains(.likes)))
  }

  private var replyManagementRoot: PostIdentity? {
    if let managedConversationRoot { return managedConversationRoot }
    guard post.replyAuthor?.userID == post.owner.id.userID else { return nil }
    return post.conversation
  }

  var body: some View {
    // Sharing and copying the link are frequent, so they open the menu instead of a submenu.
    // Groups are split by dividers: a menu section would drop its items' identifiers.
    if post.canonicalLink != nil || (exportPostImage != nil && post.available && post.id != nil) {
      // The frequent first group sits as one row of icons at the top of the menu.
      ControlGroup {
        if let url = post.canonicalLink {
          ShareLink(item: url) { Label("Share via…", systemImage: "square.and.arrow.up") }
          Button("Copy link", systemImage: "link") { ReadingClipboard.copy(url.absoluteString) }
        }
        if let exportPostImage, post.available, post.id != nil {
          Button("Share as Image", systemImage: "photo.on.rectangle.angled") {
            exportPostImage(post, translation: exportTranslation)
          }
          .accessibilityIdentifier("post-share-image")
        }
      }
      .controlGroupStyle(.compactMenu)
      Divider()
    }
    if let id = post.id { PostWindowButton(post: id, owner: post.owner) }
    if let compose, let id = post.id, post.available {
      Divider()
      Button("Reply", systemImage: "bubble.left") { compose.open(.reply(id), composeContext) }
      Button("Quote", systemImage: "quote.bubble") {
        compose.open(.quote(id), composeContext)
      }.accessibilityIdentifier("quote")
      Divider()
    }
    linkMenu
    if let recommendationFeedback { TimelineFeedbackActions(feedback: recommendationFeedback) }
    // Deleting stays last and on its own, like removal in the other menus.
    if isOwnPost, deletePost != nil, post.id != nil {
      Divider()
      Button("Delete post", systemImage: "trash", role: .destructive) {
        menuState.confirmingDelete = true
      }.accessibilityIdentifier("delete-post")
    }
  }

  @ViewBuilder private var linkMenu: some View {
    if mediaSaver != nil, post.available,
      post.mediaAccess(settings: sensitiveSettings?.settings(for: post.owner), revealed: false)
        .canExport
    {
      PostMediaSaveActions(media: post.media) { ids, choice in
        guard let mediaSaver, mediaOperations?.owner == post.owner else { return }
        let batch =
          mediaOperations?.batch(
            owner: post.owner, post: post.id, media: post.media, appearance: post.appearance)
          ?? MediaSaveBatch(
            owner: post.owner, media: post.media, post: post.id, appearance: post.appearance)
        for id in ids { batch.select(choice ?? .best, for: id) }
        batch.save(ids, using: mediaSaver)
        let presentation = MediaSavePresentation(
          owner: post.owner, media: post.media, batch: batch)
        if let mediaSaveFeedback {
          mediaSaveFeedback.show(presentation)
        } else {
          menuState.quickSave = presentation
        }
      }
    }
    Divider()
    ConversationMuteMenu(post: post)
    if isOwnPost, post.available, !post.readOnlyHistory, nativeActions?.analytics != nil {
      Button("Post analytics", systemImage: "chart.bar") { menuState.showsAnalytics = true }
        .accessibilityIdentifier("post-analytics")
    }
    if hasInteractionDirectories {
      Menu {
        if post.available, !post.readOnlyHistory, let id = post.id {
          if postInteractionDirectories.contains(.quotes) {
            Button("View quotes", systemImage: "quote.bubble") {
              openRoute?.open(.postInteractions(id, .quotes))
            }.accessibilityIdentifier("post-quote-directory")
          }
          if postInteractionDirectories.contains(.reposts) {
            Button("Reposted by", systemImage: "arrow.2.squarepath") {
              openRoute?.open(.postInteractions(id, .reposts))
            }.accessibilityIdentifier("post-repost-directory")
          }
          if postInteractionDirectories.contains(.likes),
            post.author?.id.userID == post.owner.id.userID
          {
            Button("Liked by", systemImage: "heart") {
              openRoute?.open(.postInteractions(id, .likes))
            }.accessibilityIdentifier("post-like-directory")
          }
        }
      } label: {
        Label("Post interactions", systemImage: "person.2")
      }.accessibilityIdentifier("post-interactions-menu")
    }
    if editHistoryAvailable, !post.readOnlyHistory,
      let latest = post.editHistory?.versions.last, post.available
    {
      Button("Edit history", systemImage: "clock.arrow.circlepath") {
        openRoute?.open(.editHistory(latest))
      }.accessibilityIdentifier("post-edit-history")
    }
    replyPermissionButton
    Divider()
    Menu {
      if let text = PostTranslationCopy.originalText(for: post) {
        Button("Copy text", systemImage: "doc.on.doc") {
          ReadingClipboard.copy(text)
        }
        .accessibilityIdentifier("post-copy-text")
      }
      if let translated = copyableFocalTranslation {
        Button("Copy translation", systemImage: "doc.on.doc") {
          ReadingClipboard.copy(translated)
        }
        .accessibilityIdentifier("post-copy-translation")
      }
      if shownTranslation != nil, !previewOnly, canTranslate {
        Button("Retranslate", systemImage: "arrow.clockwise") {
          translation.retranslate(
            PostTranslationSnapshot.askedInput(
              post: post, expanded: expanded, previewOnly: previewOnly,
              focalTranslation: focalTranslation, preferences: services.preferences,
              translationSettings: services.translationSettings, translation: translation))
        }
        .accessibilityIdentifier("post-retranslate")
      }
      if let source = postVideoSource, let openVideo = compose?.openWithVideo {
        Button("Post video", systemImage: "square.and.arrow.up.on.square") {
          openVideo(source, composeContext)
        }
        .accessibilityIdentifier("post-video")
      }
      if let url = post.canonicalLink {
        #if canImport(UIKit)
          Button("Open in browser", systemImage: "safari") { browser?.open(url) }
        #else
          Link(destination: url) { Label("Open in browser", systemImage: "safari") }
        #endif
      }
    } label: {
      Label("More sharing options", systemImage: "ellipsis.circle")
    }.accessibilityIdentifier("post-sharing-menu")
  }

  @ViewBuilder private var replyPermissionButton: some View {
    Group {
      if let postReportPresentation, let id = post.id, post.available,
        post.author?.id.userID != post.owner.id.userID
      {
        managementButton(
          title: String(localized: "Report on X"), image: "flag", identifier: "post-report"
        ) {
          postReportPresentation.open(PostManagementTarget(owner: post.owner, post: id))
        }
      }
      if let postManagementPresentation, let id = post.id, post.available,
        post.author?.id.userID == post.owner.id.userID
      {
        managementButton(
          title: postManagementPresentation.title(isRoot: post.replyTo == nil), image: "gearshape",
          identifier: "post-management"
        ) {
          postManagementPresentation.open(
            PostManagementRequest(
              target: PostManagementTarget(owner: post.owner, post: id), isRoot: post.replyTo == nil
            ))
        }
      }
      if let hiddenReplyPresentation, let id = post.id, post.available {
        if post.author?.id.userID == post.owner.id.userID, post.replyTo == nil {
          managementButton(
            title: String(localized: "Hidden replies"), image: "bubble.left",
            identifier: "post-hidden-replies"
          ) {
            openRoute?.open(.hiddenReplies(id))
          }
        } else if let root = replyManagementRoot, root != id, post.replyTo != nil,
          post.author?.id.userID != post.owner.id.userID
        {
          managementButton(
            title: String(localized: "Manage reply"), image: "bubble.left",
            identifier: "post-manage-reply"
          ) {
            hiddenReplyPresentation.open(
              HiddenReplyTarget(owner: post.owner, root: root, reply: id))
          }
        }
      }
    }
  }

  @ViewBuilder private func managementButton(
    title: String, image: String, identifier: String, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Label(title, systemImage: image)
    }.accessibilityIdentifier(identifier)
  }
}

extension TimelinePostView {
  /// A timeline row and the focused post both carry their more menu in the header, so their
  /// action bars have the same columns. History versions and previews have no menu.
  var hasPostMenu: Bool { !previewOnly && !post.readOnlyHistory }
  /// Outside accessibility sizes the menu hangs over the author row's trailing end.
  var showsHeaderMenu: Bool { hasPostMenu && !dynamicType.isAccessibilitySize }
  static let headerMenuGlyph: CGFloat = PostRowMetrics.headerMenuGlyph
  /// The glyph sits at the trailing edge, on the name's line in a timeline row and centred on
  /// the avatar on the focused post; its target stays 44 pt.
  func headerPostMenu(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    Menu {
      postMenuContent(translationSnapshot)
    } label: {
      Label("More post actions", systemImage: "ellipsis")
        .labelStyle(.iconOnly)
        .frame(width: Self.headerMenuGlyph, height: Self.headerMenuGlyph, alignment: .trailing)
        .frame(
          width: PostRowMetrics.headerMenuHitSize,
          height: PostRowMetrics.headerMenuHitSize,
          alignment: expanded ? .trailing : .topTrailing
        )
        .contentShape(Rectangle())
    }.foregroundStyle(PostActionBar.iconColor)
      .accessibilityIdentifier(expanded ? "post-more-actions" : "feedback-menu")
  }
  var isOwnPost: Bool { post.author?.id.userID == post.owner.id.userID }
  @ViewBuilder func editHistoryButton(inline: Bool = false) -> some View {
    if editHistoryAvailable, !post.readOnlyHistory,
      let latest = post.editHistory?.versions.last, post.available
    {
      if inline {
        ReadingActionButton(
          title: String(localized: "Edit history"), image: "clock.arrow.circlepath",
          identifier: "post-edit-history"
        ) { openRoute?.open(.editHistory(latest)) }
      } else {
        Button("Edit history", systemImage: "clock.arrow.circlepath") {
          openRoute?.open(.editHistory(latest))
        }.accessibilityIdentifier("post-edit-history")
      }
    }
  }
  func zoomSource(_ content: ReadingZoomIdentity.Content) -> ReadingZoomSource? {
    guard let zoomScope, let zoomNamespace, let entry, let child, let id = post.id else {
      return nil
    }
    return ReadingZoomSource(
      identity: ReadingZoomIdentity(
        page: zoomScope.id, owner: post.owner, entry: entry, child: child, post: id,
        content: content), namespace: zoomNamespace, scope: zoomScope)
  }

  func mediaZoomIdentity(_ media: Media) -> ReadingZoomIdentity? {
    guard let zoomScope, let entry, let child, let id = post.id else { return nil }
    return ReadingZoomIdentity(
      page: zoomScope.id, owner: post.owner, entry: entry, child: child, post: id,
      content: .media(media.id))
  }

  /// Time, then the actions, then who reposted, quoted or liked, then a hairline above the
  /// replies. The counts sit below the bar, so a first like or repost, or undoing the last
  /// one, never moves the bar under the finger. The bar has the same actions in the same
  /// columns as a timeline row, ending on the bookmark; the more menu is in the header.
  var detailFooter: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      if let date = post.createdAt {
        ReadingDate(date: date, exact: true, includesTime: true)
          .font(.footnote).foregroundStyle(.secondary).textSelection(.disabled)
      }
      PostActionBar(post: post)
      interactionCounts
      Divider()
    }.font(.callout).padding(.top, 12)
  }
  /// The focused post's counts that open who quoted, reposted or (on the account's own post)
  /// liked it, so those lists are one tap away rather than in the menu. Quotes show even when
  /// their list can't open, since the action bar has no quote count.
  @ViewBuilder var interactionCounts: some View {
    let reposts = post.counts[.reposts].flatMap { $0 > 0 ? $0 : nil }
    let likes = isOwnPost ? post.counts[.likes].flatMap { $0 > 0 ? $0 : nil } : nil
    let opensReposts = reposts != nil && postInteractionDirectories.contains(.reposts)
    let opensLikes = likes != nil && postInteractionDirectories.contains(.likes)
    if post.visibleQuoteCount != nil || opensReposts || opensLikes, let id = post.id {
      let layout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
        : AnyLayout(HStackLayout(spacing: 16))
      layout {
        if let reposts, opensReposts {
          interactionCount(
            reposts, label: reposts == 1 ? "Repost (count)" : "Reposts",
            identifier: "post-repost-count"
          ) { openRoute?.open(.postInteractions(id, .reposts)) }
        }
        if let quotes = post.visibleQuoteCount {
          let label = Self.quotesLabel(quotes)
          if postInteractionDirectories.contains(.quotes) {
            interactionCount(quotes, label: label, identifier: "post-quote-count") {
              openRoute?.open(.postInteractions(id, .quotes))
            }
          } else {
            HStack {
              ReadingCount(value: quotes)
              Text(label)
            }
          }
        }
        if let likes, opensLikes {
          interactionCount(
            likes, label: likes == 1 ? "Like (count)" : "Likes", identifier: "post-like-count"
          ) { openRoute?.open(.postInteractions(id, .likes)) }
        }
      }
    }
  }
  static func quotesLabel(_ count: Int) -> LocalizedStringKey {
    count == 1 ? "Quote (count)" : "Quotes"
  }
  func interactionCount(
    _ value: Int, label: LocalizedStringKey, identifier: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack {
        ReadingCount(value: value)
        Text(label)
      }
      .minimumTapTarget()
    }.buttonStyle(.plain).accessibilityIdentifier(identifier)
  }
  func resolveTranslationSnapshot() -> PostTranslationSnapshot {
    PostTranslationSnapshot.resolve(
      post: post, expanded: expanded, previewOnly: previewOnly,
      focalTranslation: focalTranslation, preferences: preferences,
      translationSettings: translationSettings, translation: translation)
  }

  func askedTranslationInput() -> PostTranslationInput {
    PostTranslationSnapshot.askedInput(
      post: post, expanded: expanded, previewOnly: previewOnly,
      focalTranslation: focalTranslation, preferences: preferences,
      translationSettings: translationSettings, translation: translation)
  }

  @ViewBuilder func bilingualTranslationBlock(_ translated: ReadingBody) -> some View {
    let size = expanded ? typography.detailSize : typography.bodySize
    HStack(alignment: .top, spacing: PostRowMetrics.bilingualBarSpacing) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(Color.accentColor.opacity(0.45))
        .frame(width: PostRowMetrics.bilingualBarWidth)
      PostBodyTextView(
        text: translated.text,
        script: translated.script,
        width: PostRowMetrics.bilingualTextWidth(contentWidth: width),
        fontSize: size,
        lineHeight: display.lineHeight,
        selectable: expanded || post.readOnlyHistory,
        interactive: !previewOnly,
        accessibilityIdentifier: "post-bilingual-translation")
    }
    .padding(.top, PostRowMetrics.bilingualTopPadding)
  }

  func toggleTranslation() {
    guard !previewOnly else { return }
    translation.toggle(askedTranslationInput())
  }

  /// X's quiet link above the text it translates. Its 44 pt target takes up the spacing around
  /// it and overhangs the margins of the author row and the text, which keeps its taps there,
  /// so the link sits close to both; the states without a control keep the row's height.
  /// Accessibility sizes, whose line fills the target, take no overhang.
  func translationRow(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    let overlap = PostRowMetrics.translationVerticalOverlap(
      density: density, isAccessibilitySize: dynamicType.isAccessibilitySize)
    return translationLine(translationSnapshot).font(.footnote)
      .frame(minHeight: PostRowMetrics.translationMinHeight, alignment: .leading)
      .padding(.vertical, -overlap)
  }
  static let translationOverhang: CGFloat = PostRowMetrics.translationOverhang
  /// What acts on the text that was read sits in one quiet row under it.
  @ViewBuilder func readingActions(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    if hasReadingActions(translationSnapshot) {
      Group {
        if dynamicType.isAccessibilitySize {
          VStack(alignment: .leading, spacing: 0) {
            readingActionControls(translationSnapshot)
          }
        } else {
          ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
              readingActionControls(translationSnapshot)
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 0) {
              readingActionControls(translationSnapshot)
            }
          }
        }
      }.font(.footnote)
    }
  }
  func hasReadingActions(_ translationSnapshot: PostTranslationSnapshot) -> Bool {
    translationSnapshot.copyableFocalTranslation != nil || canOpenEditHistory
  }
  var canOpenEditHistory: Bool {
    editHistoryAvailable && !post.readOnlyHistory && post.available
      && post.editHistory?.versions.last != nil
  }
  @ViewBuilder func readingActionControls(_ translationSnapshot: PostTranslationSnapshot)
    -> some View
  {
    if let translated = translationSnapshot.copyableFocalTranslation {
      ReadingActionButton(
        title: String(localized: "Copy translation"), image: "doc.on.doc",
        identifier: "post-translation-copy"
      ) {
        ReadingClipboard.copy(translated)
      }
      .buttonStyle(.plain)
    }
    if canOpenEditHistory { editHistoryButton(inline: true).buttonStyle(.plain) }
  }

  /// A shown translation names its source beside the link back to the original.
  @ViewBuilder func translationLine(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    switch translationSnapshot.displayState {
    case .translating:
      Text("Translating…").foregroundStyle(.secondary)
    case .unavailable:
      Text(
        translationSnapshot.isUsingCloudTranslation
          ? "The selected translation service isn't available."
          : "X translation isn't available for this post right now."
      )
      .foregroundStyle(.secondary)
      .accessibilityIdentifier("post-translation-unavailable")
    case .failed:
      let reason = translationSnapshot.failureReason ?? .failed
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.componentSpacing) {
        Text(translationErrorMessage(reason)).foregroundStyle(.secondary)
        if reason == .unauthorized || reason == .missingAPIKey {
          ReadingActionButton(
            title: String(localized: "Settings"), identifier: "post-translation-settings"
          ) {
            openRoute?.open(.setting(.translation))
          }
        } else {
          ReadingActionButton(
            title: String(localized: "Retry"), identifier: "post-translation-retry"
          ) {
            translation.retry(askedTranslationInput())
          }
        }
      }
      .accessibilityIdentifier("post-translation-failed")
    case .idle, .translated:
      if let result = translationSnapshot.shownTranslation {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
          Text(Self.translatedBy(result, locale: locale)).foregroundStyle(.secondary)
            .accessibilityIdentifier("post-translation")
          Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
          translationToggle(String(localized: "Show original"))
        }
      } else if translationSnapshot.canTranslate {
        translationToggle(String(localized: "Show translation"))
      }
    }
  }
  func translationToggle(_ title: String) -> some View {
    ReadingActionButton(title: title, identifier: expanded ? "translate" : "preview-translate") {
      toggleTranslation()
    }
  }

  /// Names the post's language when reported and indicates the actual provider that produced it.
  static func translatedBy(_ result: RoostDomain.Translation, locale: Locale)
    -> LocalizedStringKey
  {
    let isX = result.provider == RoostDomain.Translation.xProvider
    let language = result.detectedSource.flatMap { locale.localizedString(forLanguageCode: $0) }
    if isX {
      if let language { return "Translated from \(language) by X" }
      return "Translated by X"
    }
    let provider = result.providerDisplayName ?? result.provider
    if let language { return "Translated from \(language) by \(provider)" }
    return "Translated by \(provider)"
  }

  /// Plain localized string equivalent of `translatedBy(_:locale:)` for native UIKit labels.
  nonisolated static func translatedByString(_ result: RoostDomain.Translation, locale: Locale)
    -> String
  {
    let isX = result.provider == RoostDomain.Translation.xProvider
    let language = result.detectedSource.flatMap { locale.localizedString(forLanguageCode: $0) }
    if isX {
      if let language { return String(localized: "Translated from \(language) by X") }
      return String(localized: "Translated by X")
    }
    let provider = result.providerDisplayName ?? result.provider
    if let language { return String(localized: "Translated from \(language) by \(provider)") }
    return String(localized: "Translated by \(provider)")
  }

  @ViewBuilder func articleMedia(_ media: Media) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      ZStack(alignment: .bottomTrailing) {
        if media.kind == .video || media.kind == .animatedGIF {
          InlineMediaTile(
            media: media, owner: post.owner, images: images, environment: environment,
            openGallery: { openMedia(media, revealedMediaWarning) },
            zoomIdentity: mediaZoomIdentity(media), zoomScope: zoomScope,
            playbackContext: playbackContext, preview: { mediaTile(media) })
        } else {
          Button {
            openMedia(media, revealedMediaWarning)
          } label: {
            mediaTile(media)
          }
          .buttonStyle(.plain)
          .modifier(
            GalleryZoomAnchorModifier(identity: mediaZoomIdentity(media), scope: zoomScope))
        }
        MediaDescriptionButton(description: media.alt, isImage: media.kind == .image).padding(4)
      }
      .modifier(
        MediaContextMenu(
          media: media, post: post, images: images,
          environment: environment, open: { openMedia(media, revealedMediaWarning) }))
      MediaAttributionLine(media: media)
    }
  }

  /// A landscape phone has about 440 pt of height; media keeps the post's text in view there.
  /// Compact media keeps more of a timeline in view; a focused post shows media full size.
  var compactMedia: Bool {
    PostMediaGeometry.isCompactMedia(mediaSize: mediaSize, expanded: expanded)
  }
  var carouselHeight: CGFloat {
    PostMediaGeometry.carouselHeight(
      verticalSizeClassCompact: verticalSizeClass == .compact, compactMedia: compactMedia)
  }
  var mediaMaximumHeight: CGFloat {
    PostMediaGeometry.maximumHeight(
      verticalSizeClassCompact: verticalSizeClass == .compact, compactMedia: compactMedia)
  }
  func resolvedMediaRatio(_ media: Media, resource: RoostMedia.ImageResource? = nil) -> CGFloat? {
    if let w = media.width, let h = media.height, w > 0, h > 0 {
      return CGFloat(w) / CGFloat(h)
    }
    let resolved = resource ?? media.previewURL.flatMap { try? ImageVariantResolver.resolve($0) }
    if let resolved {
      return mediaLayout?.aspectRatio(for: resolved.identity, account: post.owner.id)
    }
    return nil
  }

  func carouselWidth(ratio: CGFloat) -> CGFloat {
    // The next item keeps a visible edge, so the row reads as one that scrolls.
    PostMediaGeometry.carouselItemWidth(
      columnWidth: width, carouselHeight: carouselHeight, itemRatio: ratio)
  }
  static let carouselPeek: CGFloat = PostMediaGeometry.carouselPeek

  @ViewBuilder var mediaGrid: some View {
    if post.media.count > 1, !dynamicType.isAccessibilitySize {
      PostMediaCarousel(
        media: post.media,
        rowState: activeRowState,
        stateKey: postStateKey,
        aspectRatio: {
          PostMediaGeometry.carouselItemAspectRatio(resolvedRatio: resolvedMediaRatio($0))
        },
        itemWidth: { carouselWidth(ratio: $0) },
        cell: { media, ratio, isCurrent in
          mediaCell(media, aspectRatio: ratio, fullWidth: true, isCarouselCurrent: isCurrent)
        }
      )
    } else {
      VStack(spacing: ReadingStyle.columnSpacing) {
        ForEach(post.media) { mediaCell($0) }
      }
    }
  }

  func mediaCell(
    _ media: Media, aspectRatio: CGFloat? = nil, fullWidth: Bool = false,
    isCarouselCurrent: Bool = true
  )
    -> some View
  {
    VStack(alignment: .leading, spacing: 4) {
      ZStack(alignment: .bottomTrailing) {
        if media.kind == .video || media.kind == .animatedGIF {
          InlineMediaTile(
            media: media, owner: post.owner, images: images, environment: environment,
            openGallery: { openMedia(media, revealedMediaWarning) },
            zoomIdentity: mediaZoomIdentity(media), zoomScope: zoomScope,
            playbackContext: playbackContext,
            isCarouselCurrent: isCarouselCurrent
          ) { mediaTile(media, grid: true, aspectRatio: aspectRatio, fullWidth: fullWidth) }
        } else {
          Button {
            openMedia(media, revealedMediaWarning)
          } label: {
            mediaTile(media, grid: true, aspectRatio: aspectRatio, fullWidth: fullWidth)
          }.buttonStyle(.plain).pointerHighlight(lift: true)
            .accessibilityIdentifier("post-media-open")
            .modifier(
              GalleryZoomAnchorModifier(identity: mediaZoomIdentity(media), scope: zoomScope))
        }
        MediaDescriptionButton(description: media.alt, isImage: media.kind == .image).padding(4)
      }
      .modifier(
        MediaContextMenu(
          media: media, post: post, images: images,
          environment: environment, open: { openMedia(media, revealedMediaWarning) })
      )
      .frame(
        height: aspectRatio.map {
          PostMediaGeometry.carouselItemHeight(
            columnWidth: width, carouselHeight: carouselHeight, itemRatio: $0)
        }
      )
      MediaAttributionLine(media: media)
    }.frame(maxWidth: .infinity)
  }

  var playbackContext: MediaPlaybackContext? {
    guard !previewOnly, let playbackResumeScope, let entry, let child, let id = post.id else {
      return nil
    }
    return playbackResumeScope.context(MediaPlaybackPlacement(entry: entry, child: child, post: id))
  }

  @ViewBuilder func mediaTile(
    _ media: Media, grid: Bool = false, aspectRatio: CGFloat? = nil, fullWidth: Bool = false
  ) -> some View {
    let resource = media.previewURL.flatMap { try? ImageVariantResolver.resolve($0) }
    let ratio: CGFloat = {
      if let aspectRatio { return aspectRatio }
      if grid, post.media.count > 1, !dynamicType.isAccessibilitySize { return 1 }
      return resolvedMediaRatio(media, resource: resource) ?? 1
    }()
    let needsDimensionLock = (media.width ?? 0) <= 0 || (media.height ?? 0) <= 0
    MediaPreviewTile(aspectRatio: ratio, maximumHeight: mediaMaximumHeight) {
      if let resource,
        let request = TimelineImageRequestPlanner.postMediaRequest(
          media: media, resource: resource, columnWidth: width, owner: post.owner,
          imageQuality: imageQuality, environment: environment, scale: scale,
          halfWidth: grid && post.media.count > 1 && !dynamicType.isAccessibilitySize && !fullWidth)
      {
        RemoteImage(
          request: request,
          loader: images, contentMode: .fill,
          showsRetryControl: true, imageLabel: media.alt ?? String(localized: "Post media"),
          onDecodedDimensions: needsDimensionLock
            ? { sourceWidth, sourceHeight in
              mediaLayout?.record(
                width: sourceWidth, height: sourceHeight, for: resource.identity,
                owner: post.owner)
            } : nil)
      } else {
        Rectangle().fill(.quaternary).overlay {
          Image(systemName: "photo").foregroundStyle(.secondary)
        }
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
    .mediaHairline()
    .accessibilityLabel(media.alt ?? String(localized: "Post media"))
  }
}
