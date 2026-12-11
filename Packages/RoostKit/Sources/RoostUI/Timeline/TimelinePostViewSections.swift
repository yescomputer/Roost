import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

extension TimelinePostView {
  /// A timeline row and the focused post both carry their more menu in the header, so their
  /// action bars have the same columns. History versions and previews have no menu.
  var hasPostMenu: Bool { !previewOnly && !post.readOnlyHistory }
  /// Outside accessibility sizes the menu hangs over the author row's trailing end.
  var showsHeaderMenu: Bool { hasPostMenu && !dynamicType.isAccessibilitySize }
  static let headerMenuGlyph: CGFloat = 20
  /// The glyph sits at the trailing edge, on the name's line in a timeline row and centred on
  /// the avatar on the focused post; its target stays 44 pt.
  var headerPostMenu: some View {
    Menu {
      postMenu
    } label: {
      Label("More post actions", systemImage: "ellipsis")
        .labelStyle(.iconOnly)
        .frame(width: Self.headerMenuGlyph, height: Self.headerMenuGlyph, alignment: .trailing)
        .frame(width: 44, height: 44, alignment: expanded ? .trailing : .topTrailing)
        .contentShape(Rectangle())
    }.foregroundStyle(PostActionBar.iconColor)
      .accessibilityIdentifier(expanded ? "post-more-actions" : "feedback-menu")
  }
  @ViewBuilder func linkMenu() -> some View {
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
          quickSave = presentation
        }
      }
    }
    Divider()
    ConversationMuteMenu(post: post)
    if isOwnPost, post.available, !post.readOnlyHistory, nativeActions?.analytics != nil {
      Button("Post analytics", systemImage: "chart.bar") { showsAnalytics = true }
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
    editHistoryButton()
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
          translation.retranslate(translationInput(asked: true))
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
  var isOwnPost: Bool { post.author?.id.userID == post.owner.id.userID }
  /// Post Video was observed on another account's public video post. It needs exactly that
  /// one video, an allowed media decision, and the author's username for the source address;
  /// an unstated or restricted case is closed rather than guessed.
  var postVideoSource: DraftVideoSource? {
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
  var hasInteractionDirectories: Bool {
    post.available && !post.readOnlyHistory && post.id != nil
      && (postInteractionDirectories.contains(.quotes)
        || postInteractionDirectories.contains(.reposts)
        || (isOwnPost && postInteractionDirectories.contains(.likes)))
  }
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
  @ViewBuilder var replyPermissionButton: some View {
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
  @ViewBuilder func managementButton(
    title: String, image: String, identifier: String, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Label(title, systemImage: image)
    }.accessibilityIdentifier(identifier)
  }
  var replyManagementRoot: PostIdentity? {
    if let managedConversationRoot { return managedConversationRoot }
    guard post.replyAuthor?.userID == post.owner.id.userID else { return nil }
    return post.conversation
  }
  var isUsingCloudTranslation: Bool {
    translationSettings?.isUsingCloudService == true
  }
  var isReplyTranslationScene: Bool {
    post.replyTo != nil || (!expanded && focalTranslation != nil && focalTranslation?.post != post.id)
  }
  var resolvedSourceLanguage: String? {
    let raw = post.text.map { String($0.characters) }
    return TranslationLanguageDetector.resolveSourceLanguage(
      declared: post.language, embeddedSource: post.translation?.sourceLanguage, text: raw)
  }
  var effectiveAutomaticTranslation: Bool {
    guard preferences?.translationDisplayMode != .original,
      preferences?.automaticTranslation == true
    else { return false }
    let sceneEnabled =
      isReplyTranslationScene
      ? (preferences?.autoTranslateReplies != false)
      : (preferences?.autoTranslateTimelinePosts != false)
    guard sceneEnabled else { return false }
    if let skipped = preferences?.translationSkipLanguages,
      skipped.shouldSkip(sourceLanguage: resolvedSourceLanguage)
    {
      return false
    }
    if isUsingCloudTranslation {
      return translationSettings?.isActiveCloudServiceReadyForAuto == true
    }
    return true
  }
  var showsTranslation: Bool {
    expanded || preferences?.previewTranslation != false || effectiveAutomaticTranslation
  }
  /// The translation the post shows now; one of text the post no longer shows counts as none.
  var shownTranslation: RoostDomain.Translation? {
    guard showsTranslation else { return nil }
    let request = translationBinding
    return translation.displayState(for: request).visibleTranslation(for: request?.textRevision)
  }
  var exportTranslation: PostImageTranslation? {
    guard let shown = shownTranslation, !shown.text.isEmpty else { return nil }
    return PostImageTranslation(
      text: shown.text, sourceLanguage: shown.detectedSource,
      providerName: shown.provider == RoostDomain.Translation.xProvider
        ? nil : (shown.providerDisplayName ?? shown.provider))
  }
  var copyableFocalTranslation: String? {
    PostTranslationCopy.focalTranslatedText(
      post: post, expanded: expanded,
      focalOwner: focalTranslation?.owner, focalPost: focalTranslation?.post,
      shownTranslation: shownTranslation)
  }
  /// In `.translation` mode (default) and manual `.original` reveal, a translation replaces the
  /// post's text. In `.bilingual` mode, the original body stays visible and the translated text
  /// renders directly beneath it via `bilingualTranslatedBody`.
  var shownBody: ReadingBody? {
    guard let shown = shownTranslation else { return post.readingBody }
    if preferences?.translationDisplayMode == .bilingual {
      return post.readingBody
    }
    let text = shown.rendered(original: post.textDocument)
    return ReadingBody(text: text, script: TextScript(text))
  }
  var bilingualTranslatedBody: ReadingBody? {
    guard preferences?.translationDisplayMode == .bilingual,
      let shown = shownTranslation
    else { return nil }
    let text = shown.rendered(original: post.textDocument)
    return ReadingBody(text: text, script: TextScript(text))
  }

  @ViewBuilder func bilingualTranslationBlock(_ translated: ReadingBody) -> some View {
    let size = expanded ? typography.detailSize : typography.bodySize
    let isRTL = translated.script.rightToLeft
    HStack(alignment: .top, spacing: 8) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(Color.accentColor.opacity(0.45))
        .frame(width: 3)
      Text(translated.text)
        .font(.system(size: size))
        .readingLineSpacing(cjk: translated.script.cjk, size: size)
        .multilineTextAlignment(isRTL ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
        .modifier(PostBodySelection(enabled: expanded || post.readOnlyHistory))
        .accessibilityIdentifier("post-bilingual-translation")
    }
    .padding(.top, 2)
  }

  var canTranslate: Bool {
    guard post.available, !post.readOnlyHistory, post.text?.characters.isEmpty == false else {
      return false
    }
    if isUsingCloudTranslation { return true }
    return post.translation != nil || post.translatable != false
  }
  var effectiveTargetIdentifier: String {
    TranslationTargetLanguage.effectiveIdentifier(
      configured: preferences?.translationTargetLanguage ?? TranslationTargetLanguage.appLocaleCode,
      preferredLocalization: Bundle.main.preferredLocalizations.first)
  }
  var translationTarget: String {
    isUsingCloudTranslation
      ? effectiveTargetIdentifier
      : XPostTranslation.target(for: effectiveTargetIdentifier)
  }
  /// The request hashes the post's text, so a post builds it only once a translation can start
  /// on its own or was asked for; until then it shows the link that asks.
  var translationBinding: PostTranslationRequest? { translationRequest(asked: false) }
  func translationRequest(asked: Bool) -> PostTranslationRequest? {
    let wanted =
      asked || translation.hasRequest
      || (canTranslate && !previewOnly && effectiveAutomaticTranslation)
    guard wanted, let id = post.id, let revision = post.textRevision else { return nil }
    let providerKey = translationSettings?.activeProviderKey ?? RoostDomain.Translation.xProvider
    let fingerprint = translationSettings?.activeConfigurationFingerprint ?? "x-v1"
    let sourceText: String? =
      providerKey == RoostDomain.Translation.xProvider
      ? nil
      : (post.readingBody.map { String($0.text.characters) }
        ?? post.text.map { String($0.characters) })
    return PostTranslationRequest(
      owner: post.owner, post: id, textRevision: revision, target: translationTarget,
      sourceText: sourceText, providerKey: providerKey, configurationFingerprint: fingerprint)
  }
  /// Active as far as this post knows; the lifecycle adds visibility, exposure and scene state.
  var translationInput: PostTranslationInput { translationInput(asked: false) }
  func translationInput(asked: Bool) -> PostTranslationInput {
    PostTranslationInput(
      request: translationRequest(asked: asked),
      embedded: isUsingCloudTranslation ? nil : post.translation,
      automatic: effectiveAutomaticTranslation,
      eligible: canTranslate && !previewOnly, active: !previewOnly)
  }
  func toggleTranslation() {
    guard !previewOnly else { return }
    translation.toggle(translationInput(asked: true))
  }

  /// X's quiet link above the text it translates. Its 44 pt target takes up the spacing around
  /// it and overhangs the margins of the author row and the text, which keeps its taps there,
  /// so the link sits close to both; the states without a control keep the row's height.
  /// Accessibility sizes, whose line fills the target, take no overhang.
  var translationRow: some View {
    let overhang: CGFloat = dynamicType.isAccessibilitySize ? 0 : Self.translationOverhang
    return translationLine.font(.footnote)
      .frame(minHeight: 45, alignment: .leading)
      .padding(.vertical, -(ReadingLayout(density).componentSpacing + overhang))
  }
  static let translationOverhang: CGFloat = 6
  /// What acts on the text that was read sits in one quiet row under it.
  @ViewBuilder var readingActions: some View {
    if hasReadingActions {
      Group {
        if dynamicType.isAccessibilitySize {
          VStack(alignment: .leading, spacing: 0) { readingActionControls }
        } else {
          ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) { readingActionControls }
              .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 0) { readingActionControls }
          }
        }
      }.font(.footnote)
    }
  }
  var hasReadingActions: Bool { copyableFocalTranslation != nil || canOpenEditHistory }
  var canOpenEditHistory: Bool {
    editHistoryAvailable && !post.readOnlyHistory && post.available
      && post.editHistory?.versions.last != nil
  }
  var hasTranslationControls: Bool {
    guard showsTranslation else { return false }
    switch translation.displayState(for: translationBinding) {
    case .translating, .unavailable, .failed: return true
    case .idle, .translated: return shownTranslation != nil || canTranslate
    }
  }
  @ViewBuilder var readingActionControls: some View {
    if let translated = copyableFocalTranslation {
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
  @ViewBuilder var translationLine: some View {
    switch translation.displayState(for: translationBinding) {
    case .translating:
      Text("Translating…").foregroundStyle(.secondary)
    case .unavailable:
      Text(
        isUsingCloudTranslation
          ? "The selected translation service isn't available."
          : "X translation isn't available for this post right now."
      )
      .foregroundStyle(.secondary)
      .accessibilityIdentifier("post-translation-unavailable")
    case .failed:
      let reason = translation.failureReason(for: translationBinding) ?? .failed
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.componentSpacing) {
        Text(translationErrorMessage(reason)).foregroundStyle(.secondary)
        if reason == .unauthorized || reason == .missingAPIKey {
          ReadingActionButton(
            title: String(localized: "Settings"), identifier: "post-translation-settings"
          ) {
            openRoute?.open(.setting(.translation))
          }
        } else {
          ReadingActionButton(title: String(localized: "Retry"), identifier: "post-translation-retry")
          {
            translation.retry(translationInput(asked: true))
          }
        }
      }
      .accessibilityIdentifier("post-translation-failed")
    case .idle, .translated:
      if let result = shownTranslation {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
          Text(Self.translatedBy(result, locale: locale)).foregroundStyle(.secondary)
            .accessibilityIdentifier("post-translation")
          Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
          translationToggle(String(localized: "Show original"))
        }
      } else if canTranslate {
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

  @ViewBuilder func articleMedia(_ media: Media) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      ZStack(alignment: .bottomTrailing) {
        if media.kind == .video || media.kind == .animatedGIF {
          InlineMediaTile(
            media: media, owner: post.owner, images: images, environment: environment,
            openGallery: { openMedia(media, revealedMediaWarning) }, zoomSource: nil,
            playbackContext: playbackContext, preview: { mediaTile(media) })
        } else {
          Button {
            openMedia(media, revealedMediaWarning)
          } label: {
            mediaTile(media)
          }
          .buttonStyle(.plain)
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
  var compactMedia: Bool { mediaSize == .compact && !expanded }
  var carouselHeight: CGFloat {
    verticalSizeClass == .compact ? 220 : compactMedia ? 160 : 300
  }
  var mediaMaximumHeight: CGFloat {
    verticalSizeClass == .compact || compactMedia ? 220 : ReadingStyle.mediaMaximumHeight
  }
  func resolvedMediaRatio(_ media: Media) -> CGFloat? {
    if let w = media.width, let h = media.height, w > 0, h > 0 {
      return CGFloat(w) / CGFloat(h)
    }
    if let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) {
      return mediaLayout?.aspectRatio(for: resource.identity, account: post.owner.id)
    }
    return nil
  }

  func carouselWidth(_ media: Media) -> CGFloat {
    let ratio: CGFloat = (resolvedMediaRatio(media) ?? 0) > 1 ? 1.2 : 2 / 3
    // The next item keeps a visible edge, so the row reads as one that scrolls.
    return min(max(1, width - Self.carouselPeek), carouselHeight * ratio)
  }
  static let carouselPeek: CGFloat = 24

  @ViewBuilder var mediaGrid: some View {
    if post.media.count > 1, !dynamicType.isAccessibilitySize {
      ScrollView(.horizontal) {
        HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
          ForEach(post.media) { media in
            let ratio: CGFloat = (resolvedMediaRatio(media) ?? 0) > 1 ? 1.2 : 2 / 3
            mediaCell(media, aspectRatio: ratio, fullWidth: true)
              .frame(width: carouselWidth(media))
          }
        }.scrollTargetLayout()
      }.scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
        .scrollPosition(id: $selectedMedia, anchor: .leading)
        .accessibilityIdentifier("post-media-carousel")
        // The position sits at the leading corner of the current item, which snaps there; the
        // trailing corners belong to an image's Retry and the ALT button.
        .overlay(alignment: .topLeading) {
          let index = post.media.firstIndex { $0.id == selectedMedia } ?? 0
          Text("\(index + 1) of \(post.media.count)")
            .font(.caption.weight(.semibold)).monospacedDigit()
            .padding(.horizontal, 8).padding(.vertical, 5)
            .mediaBadge(in: Capsule()).padding(8)
            .allowsHitTesting(false).accessibilityIdentifier("post-media-position")
        }
    } else {
      VStack(spacing: ReadingStyle.columnSpacing) {
        ForEach(post.media) { mediaCell($0) }
      }
    }
  }

  func mediaCell(_ media: Media, aspectRatio: CGFloat? = nil, fullWidth: Bool = false)
    -> some View
  {
    VStack(alignment: .leading, spacing: 4) {
      ZStack(alignment: .bottomTrailing) {
        if media.kind == .video || media.kind == .animatedGIF {
          InlineMediaTile(
            media: media, owner: post.owner, images: images, environment: environment,
            openGallery: { openMedia(media, revealedMediaWarning) },
            zoomSource: zoomSource(.media(media.id)),
            playbackContext: playbackContext
          ) { mediaTile(media, grid: true, aspectRatio: aspectRatio, fullWidth: fullWidth) }
        } else {
          Button {
            openMedia(media, revealedMediaWarning)
          } label: {
            mediaTile(media, grid: true, aspectRatio: aspectRatio, fullWidth: fullWidth)
          }.buttonStyle(.plain).pointerHighlight(lift: true)
            .accessibilityIdentifier("post-media-open")
            .modifier(
              ReadingZoomSourceModifier(source: zoomSource(.media(media.id)), owner: post.owner))
        }
        MediaDescriptionButton(description: media.alt, isImage: media.kind == .image).padding(4)
      }
      .modifier(
        MediaContextMenu(
          media: media, post: post, images: images,
          environment: environment, open: { openMedia(media, revealedMediaWarning) })
      )
      .frame(
        height: aspectRatio.map { min(max(1, width - Self.carouselPeek), carouselHeight * $0) / $0 }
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
    let ratio: CGFloat = {
      if let aspectRatio { return aspectRatio }
      if grid, post.media.count > 1, !dynamicType.isAccessibilitySize { return 1 }
      return resolvedMediaRatio(media) ?? 1
    }()
    let needsDimensionLock = (media.width ?? 0) <= 0 || (media.height ?? 0) <= 0
    MediaPreviewTile(aspectRatio: ratio, maximumHeight: mediaMaximumHeight) {
      if let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) {
        RemoteImage(
          request: ImageRequest(
            resource: resource, access: .account(post.owner), preference: imageQuality,
            environment: environment,
            maximumDimension: ImageRequest.displayDimension(
              (grid && post.media.count > 1 && !dynamicType.isAccessibilitySize && !fullWidth
                ? width / 2 : width) * scale)),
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
