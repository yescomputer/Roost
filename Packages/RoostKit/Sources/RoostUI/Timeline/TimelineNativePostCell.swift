#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Native `UICollectionViewCell` rendering ordinary timeline post rows directly with UIKit +
  /// CoreGraphics using the single shared `PostRowLayoutCalculator`, `PostMenuBuilder`, and
  /// `PostActionBar` definitions. Zero `UIHostingConfiguration`, zero AutoLayout `systemLayoutSizeFitting`.
  @MainActor final class TimelineNativePostCell: UICollectionViewCell {
    // MARK: - Bound Page & Row State

    private(set) var boundItemID: TimelineListItemID?
    var configuredEnvironmentGeneration: UInt64 = 0
    weak var controller: TimelineCollectionViewController?

    var payload: TimelineListItemContent.RowPayload?
    var post: PostRowModel?
    var occurrence: OccurrenceIdentity?
    var dependencies: TimelineHostedCellDependencies?
    var environment: TimelineHostedEnvironment?
    var rowStateKey: TimelineRowStateKey?
    var feedbackContext: (position: FeedbackPosition, tree: TimelineFeedback)?
    var previousBookmarked: Bool?

    // MARK: - Exposure & Async Tasks

    let exposureSlot = UUID()
    var isDisplayed = false
    var isHalfVisible = false
    var isTenthVisible = false
    var lastReportedExposureVisible = false
    var lastExposureOccurrence: OccurrenceIdentity?
    var lastExposureRenderingID: UUID?

    var reuseGeneration: UInt64 = 0
    var feedbackRestoreTask: Task<Void, Never>?
    var translationAutoTask: Task<Void, Never>?
    var translationRunTask: Task<Void, Never>?
    var lastTranslationInput: PostTranslationInput?
    var lastTranslationAttemptID: UUID?
    var activeTranslationModel: PostTranslationModel?
    var lastObservedTextExpanded = false
    var lastObservedTranslationState: PostTranslationState = .idle
    var lastObservedBookmarkRemoved = false
    var lastObservedDeleting = false
    var cachedTranslationSnapshot: PostTranslationSnapshot?
    var lastActionMeasurements: [PostRowLayout.ActionMeasurement] = []
    var cachedLayout: PostRowLayout?
    var cachedLayoutWidth: CGFloat = 0

    // MARK: - Reused Subviews

    private let focusBackgroundView = UIView()
    private let pinnedLabel = UILabel()
    private let repostedByButton = NativeRepostedByButton()
    private let avatarButton = NativeAvatarButton()
    private let headerView = NativePostHeaderView()
    private let headerMenuButton = UIButton(type: .system)
    private let replyingToLabel = UILabel()
    private let translationRowView = NativePostTranslationRowView()
    private let bodyTextView = NativePostTextView()
    private let collapseButton = BoundedPostControl()
    private let bilingualBarView = UIView()
    private let bilingualTextView = NativePostTextView()
    let actionBarView = NativePostActionBarView()
    private let bookmarkRemovedLabel = UILabel()
    private let deletingInlineView = UILabel()
    private let deletingOverlayView = UIVisualEffectView(
      effect: UIBlurEffect(style: .regular))
    private let deletingOverlayLabel = UILabel()
    private let deletingSpinner = UIActivityIndicatorView(style: .medium)
    private let dividerView = UIView()
    private var tapGesture: UITapGestureRecognizer!

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      contentView.backgroundColor = .clear
      setupSubviews()
      setupInteractions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
      feedbackRestoreTask?.cancel()
      translationAutoTask?.cancel()
      translationRunTask?.cancel()
      NativeRelativeDateTicker.shared.unsubscribe(self)
      endExposureImmediately()
    }

    private func setupSubviews() {
      focusBackgroundView.backgroundColor = .clear
      focusBackgroundView.isUserInteractionEnabled = false
      contentView.addSubview(focusBackgroundView)

      pinnedLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
      pinnedLabel.textColor = .secondaryLabel
      pinnedLabel.isHidden = true
      contentView.addSubview(pinnedLabel)

      repostedByButton.isHidden = true
      contentView.addSubview(repostedByButton)

      avatarButton.isHidden = true
      contentView.addSubview(avatarButton)

      headerView.isHidden = true
      contentView.addSubview(headerView)

      headerMenuButton.tintColor = UIColor(PostActionBar.iconColor)
      headerMenuButton.setImage(PostMenuUIKitBuilder.symbolImage("ellipsis"), for: .normal)
      headerMenuButton.showsMenuAsPrimaryAction = true
      headerMenuButton.accessibilityIdentifier = "feedback-menu"
      headerMenuButton.accessibilityLabel = String(localized: "More post actions")
      headerMenuButton.contentHorizontalAlignment = .trailing
      headerMenuButton.contentVerticalAlignment = .top
      headerMenuButton.isHidden = true
      // Attach deferred menu once at cell creation; zero menu allocation during scrolling.
      headerMenuButton.menu = PostMenuUIKitBuilder.makeDeferredMenu { [weak self] in
        guard let self else { return ([], nil, { _ in }) }
        return self.buildLiveMenuBundle(sourceView: self.headerMenuButton)
      }
      contentView.addSubview(headerMenuButton)

      replyingToLabel.textColor = .secondaryLabel
      replyingToLabel.numberOfLines = 1
      replyingToLabel.isHidden = true
      contentView.addSubview(replyingToLabel)

      translationRowView.isHidden = true
      contentView.addSubview(translationRowView)

      bodyTextView.isHidden = true
      contentView.addSubview(bodyTextView)

      collapseButton.contentStyle = .reading
      collapseButton.isHidden = true
      contentView.addSubview(collapseButton)

      bilingualBarView.layer.cornerRadius = 1.5
      bilingualBarView.isUserInteractionEnabled = false
      bilingualBarView.isHidden = true
      contentView.addSubview(bilingualBarView)

      bilingualTextView.isHidden = true
      contentView.addSubview(bilingualTextView)

      actionBarView.isHidden = true
      contentView.addSubview(actionBarView)

      bookmarkRemovedLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
      bookmarkRemovedLabel.textColor = .secondaryLabel
      bookmarkRemovedLabel.text = String(
        localized: "Bookmark removed. Refresh to update this list.")
      bookmarkRemovedLabel.accessibilityIdentifier = "bookmark-removed-notice"
      bookmarkRemovedLabel.isHidden = true
      contentView.addSubview(bookmarkRemovedLabel)

      deletingInlineView.font = UIFont.preferredFont(forTextStyle: .callout)
      deletingInlineView.textColor = .secondaryLabel
      deletingInlineView.text = String(localized: "Deleting…")
      deletingInlineView.accessibilityIdentifier = "post-deleting"
      deletingInlineView.isHidden = true
      contentView.addSubview(deletingInlineView)

      dividerView.backgroundColor = .separator
      dividerView.isUserInteractionEnabled = false
      contentView.addSubview(dividerView)

      deletingOverlayView.layer.cornerRadius = ReadingStyle.cardRadius
      deletingOverlayView.clipsToBounds = true
      deletingOverlayView.isHidden = true
      deletingOverlayView.accessibilityIdentifier = "post-deleting"
      deletingOverlayLabel.text = String(localized: "Deleting…")
      deletingOverlayLabel.font = UIFont.preferredFont(forTextStyle: .callout)
      deletingOverlayLabel.textColor = .label
      deletingOverlayView.contentView.addSubview(deletingSpinner)
      deletingOverlayView.contentView.addSubview(deletingOverlayLabel)
      contentView.addSubview(deletingOverlayView)

      // Keep body text above action bar so inline Show more / tail links win over overlapping edges.
      contentView.bringSubviewToFront(bodyTextView)
      contentView.bringSubviewToFront(bilingualTextView)
      contentView.bringSubviewToFront(headerMenuButton)
      contentView.bringSubviewToFront(deletingOverlayView)
    }

    private func setupInteractions() {
      let tap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
      tap.delegate = self
      tap.cancelsTouchesInView = false
      contentView.addGestureRecognizer(tap)
      tapGesture = tap

      let contextMenu = UIContextMenuInteraction(delegate: self)
      contentView.addInteraction(contextMenu)

      let drag = UIDragInteraction(delegate: self)
      drag.isEnabled = true
      contentView.addInteraction(drag)
    }

    // MARK: - Configuration

    func configure(
      itemID: TimelineListItemID,
      payload: TimelineListItemContent.RowPayload,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment,
      controller: TimelineCollectionViewController
    ) {
      guard let child = payload.row.children.first, case .post(let post) = child.content else {
        return
      }

      let itemChanged = boundItemID != itemID
      if itemChanged {
        endExposureImmediately()
        suspendActiveTranslation()
        reuseGeneration &+= 1
        previousBookmarked = post.viewer[.bookmarked]
      }

      self.boundItemID = itemID
      self.payload = payload
      self.post = post
      self.occurrence = payload.row.renderingChildren.first?.occurrence
      self.dependencies = dependencies
      self.environment = environment
      self.controller = controller
      self.configuredEnvironmentGeneration = controller.environmentGeneration

      let renderedID = payload.row.renderingChildren.first?.id
      let stateItem: TimelineRowStateKey.Item =
        renderedID == .focal
        ? .focal(dependencies.query, dependencies.account)
        : .entry(payload.row.id, child: child.id)
      let key = TimelineRowStateKey(item: stateItem, placement: .post(post.id))
      self.rowStateKey = key

      // Track For You recommendation feedback context
      if let feedback = environment.postActions.timelineFeedback, feedback.available,
        let (position, tree) = dependencies.model.feedbackContext(
          entry: payload.row.id, child: occurrence?.childID)
      {
        self.feedbackContext = (position, tree)
        if feedback.needsRestore(position) {
          let token = reuseGeneration
          feedbackRestoreTask?.cancel()
          feedbackRestoreTask = Task { @MainActor [weak self] in
            await feedback.restore(position)
            guard let self, !Task.isCancelled, self.reuseGeneration == token else { return }
            self.setNeedsUpdateProperties()
          }
        }
      } else {
        self.feedbackContext = nil
        feedbackRestoreTask?.cancel()
        feedbackRestoreTask = nil
      }

      // Track bookmark true -> false confirmation on Bookmarks timeline
      syncBookmarkRemovedState(for: post)

      applyStaticVisualConfiguration(
        payload: payload, post: post, dependencies: dependencies, environment: environment)
      cachedLayout = nil
      cachedLayoutWidth = 0
      cachedTranslationSnapshot = nil

      // Run initial observable binding synchronously so preferredLayoutAttributesFitting has exact
      // action measurements immediately; iOS 26 updateProperties() tracks subsequent mutations.
      applyObservableProperties(allowHeightInvalidation: false, initialConfigure: true)
      setNeedsLayout()
    }

    private func applyStaticVisualConfiguration(
      payload: TimelineListItemContent.RowPayload,
      post: PostRowModel,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment
    ) {
      let display = environment.readingDisplay
      let accentUI = UIColor(display.accent)
      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let scale = max(1, traitCollection.displayScale)
      let locale = Locale.current

      focusBackgroundView.backgroundColor =
        payload.focused ? accentUI.withAlphaComponent(0.12) : .clear

      if payload.row.pinned {
        pinnedLabel.isHidden = false
        let attachment = NSTextAttachment()
        attachment.image = PostMenuUIKitBuilder.symbolImage("pin")?
          .withConfiguration(UIImage.SymbolConfiguration(textStyle: .caption1))
          .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
        let str = NSMutableAttributedString(attachment: attachment)
        str.append(NSAttributedString(string: " " + String(localized: "Pinned")))
        pinnedLabel.attributedText = str
      } else {
        pinnedLabel.isHidden = true
      }

      if let repostedBy = post.repostedBy {
        repostedByButton.isHidden = false
        repostedByButton.configure(
          repostedBy: repostedBy,
          enabled: post.repostedByUser != nil,
          metadataSize: display.typography.metadataSize,
          isRTL: isRTL
        ) { [weak self] in
          guard let user = self?.post?.repostedByUser else { return }
          self?.environment?.openRoute?.open(.user(.id(user)))
        }
      } else {
        repostedByButton.isHidden = true
      }

      if let author = post.author {
        avatarButton.isHidden = false
        avatarButton.configure(
          author: author,
          owner: post.owner,
          images: dependencies.images,
          environment: dependencies.mediaEnvironment,
          scale: scale
        ) { [weak self] in
          self?.environment?.openRoute?.open(.user(.id(author.id)))
        }
      } else {
        avatarButton.isHidden = true
      }

      let prefs = environment.readingServices.preferences
      let hasPostMenu = !post.readOnlyHistory
      headerView.isHidden = post.author == nil
      headerView.configure(
        author: post.author,
        createdAt: post.readOnlyHistory ? nil : post.createdAt,
        typography: display.typography,
        accent: accentUI,
        showAuthorHandle: prefs?.showAuthorHandle != false,
        showVerificationBadge: prefs?.showVerificationBadge != false,
        hasHeaderMenu: hasPostMenu,
        isRTL: isRTL,
        locale: locale,
        onTapAuthor: post.author.map { author in
          { [weak self] in self?.environment?.openRoute?.open(.user(.id(author.id))) }
        })

      headerMenuButton.isHidden = !hasPostMenu

      if let handle = post.replyHandle, post.replyTo != nil {
        replyingToLabel.isHidden = false
        replyingToLabel.font = UIFont.systemFont(ofSize: display.typography.metadataSize)
        replyingToLabel.text = String(localized: "Replying to @\(handle)")
      } else {
        replyingToLabel.isHidden = true
      }

      bilingualBarView.backgroundColor = accentUI.withAlphaComponent(0.45)

      if headerView.needsRelativeDateTicks {
        NativeRelativeDateTicker.shared.subscribe(self) { [weak self] in
          self?.headerView.refreshDateText()
        }
      } else {
        NativeRelativeDateTicker.shared.unsubscribe(self)
      }
    }

    // MARK: - iOS 26 Observable Property Tracking

    override func updateProperties() {
      super.updateProperties()
      applyObservableProperties(allowHeightInvalidation: true, initialConfigure: false)
    }

    func applyObservableProperties(
      allowHeightInvalidation: Bool, initialConfigure: Bool
    ) {
      guard let post, let environment, let dependencies, let rowStateKey else { return }

      // 1. Check For You feedback state: if active controls appear, switch cell to hosted!
      if let feedback = environment.postActions.timelineFeedback,
        let feedbackCtx = feedbackContext
      {
        let state = feedback.state(at: feedbackCtx.position)
        let activeControls =
          state?.current != nil || state?.result != nil || state?.restored == false
        if activeControls, let itemID = boundItemID {
          controller?.reconcileCellKindIfNeeded(for: itemID)
          return
        }
      }

      // 2. Deleting overlay state
      let isDeleting = environment.postActions.deletion?.isPending(post) == true
      let deletingChanged = isDeleting != lastObservedDeleting
      lastObservedDeleting = isDeleting
      deletingInlineView.isHidden = !isDeleting
      deletingOverlayView.isHidden = !isDeleting
      if isDeleting {
        deletingSpinner.startAnimating()
      } else {
        deletingSpinner.stopAnimating()
      }
      contentView.isUserInteractionEnabled = !isDeleting

      // 3. Page-scoped row state: expand/collapse, translation, bookmark removed
      let rowState = environment.postContext.rowState
      let showFullText = rowState?.isTextExpanded(for: rowStateKey) ?? false
      let translationModel = rowState?.translation(for: rowStateKey)
      if activeTranslationModel !== translationModel {
        activeTranslationModel?.suspend()
        activeTranslationModel = translationModel
        lastTranslationInput = nil
        lastTranslationAttemptID = nil
      }

      let translationSnapshot: PostTranslationSnapshot? = translationModel.map { model in
        PostTranslationSnapshot.resolve(
          post: post,
          expanded: false,
          previewOnly: false,
          focalTranslation: nil,
          preferences: environment.readingServices.preferences,
          translationSettings: environment.readingServices.translationSettings,
          translation: model)
      }
      cachedTranslationSnapshot = translationSnapshot

      let currentTranslationState = translationModel?.state ?? .idle
      let bookmarkRemovedFlag = rowState?.isBookmarkRemoved(for: rowStateKey) ?? false
      let showBookmarkRemoved =
        dependencies.query.timeline == .bookmarks
        && bookmarkRemovedFlag
        && post.viewer[.bookmarked] != true
        && environment.postActions.interactions?.isPending(.bookmark, of: post) != true
      bookmarkRemovedLabel.isHidden = !showBookmarkRemoved

      let layoutAffectingStateChanged =
        deletingChanged
        || showFullText != lastObservedTextExpanded
        || currentTranslationState != lastObservedTranslationState
        || showBookmarkRemoved != lastObservedBookmarkRemoved

      lastObservedTextExpanded = showFullText
      lastObservedTranslationState = currentTranslationState
      lastObservedBookmarkRemoved = showBookmarkRemoved

      // 4. Drive translation row & automatic lifecycle
      let display = environment.readingDisplay
      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let locale = Locale.current
      if let translationSnapshot, let translationModel {
        if translationSnapshot.hasTranslationControls {
          translationRowView.isHidden = false
          translationRowView.configure(
            snapshot: translationSnapshot,
            accent: display.accent,
            locale: locale,
            isRTL: isRTL,
            onToggle: { [weak self] in self?.toggleTranslation() },
            onRetry: { [weak self] in self?.retryTranslation() },
            onOpenSettings: { [weak self] in
              self?.environment?.openRoute?.open(.setting(.translation))
            })
        } else {
          translationRowView.isHidden = true
        }
        syncTranslationLifecycle(model: translationModel, snapshot: translationSnapshot)
      } else {
        translationRowView.isHidden = true
      }

      // 5. Action bar: targeted update if already configured, full configure on first pass
      let actionSizeChanged: Bool
      if initialConfigure || lastActionMeasurements.isEmpty {
        lastActionMeasurements = actionBarView.configure(
          post: post,
          preferences: environment.readingServices.preferences,
          interactions: environment.postActions.interactions,
          confirmation: environment.readingServices.actionConfirmation,
          compose: environment.postActions.compose,
          canExportImage: environment.postActions.exportPostImage != nil,
          locale: locale,
          isRTL: isRTL,
          callbacks: NativePostActionBarView.Callbacks(
            openReply: { [weak self] id, ctx in
              self?.environment?.postActions.compose?.open(.reply(id), ctx)
            },
            openQuote: { [weak self] id, ctx in
              self?.environment?.postActions.compose?.open(.quote(id), ctx)
            },
            presentShare: { [weak self] url, source in
              self?.controller?.presentShareSheet(url: url, sourceView: source)
            },
            exportImage: { [weak self] p in
              self?.environment?.postActions.exportPostImage?(p, translation: nil)
            }))
        actionBarView.isHidden = lastActionMeasurements.isEmpty
        actionSizeChanged = false
      } else {
        actionSizeChanged = actionBarView.updateInteractiveStatesOnly(
          post: post,
          preferences: environment.readingServices.preferences,
          interactions: environment.postActions.interactions,
          confirmation: environment.readingServices.actionConfirmation,
          compose: environment.postActions.compose,
          locale: locale)
        if actionSizeChanged {
          lastActionMeasurements = actionBarView.lastMeasurements
        }
      }

      if layoutAffectingStateChanged || actionSizeChanged {
        let oldHeight = cachedLayout?.totalHeight
        cachedLayout = nil
        cachedLayoutWidth = 0
        if allowHeightInvalidation, bounds.width > 0,
          let nextLayout = resolveLayout(forWidth: bounds.width)
        {
          setNeedsLayout()
          if let oldHeight, abs(nextLayout.totalHeight - oldHeight) > 0.5, let itemID = boundItemID
          {
            controller?.invalidateNativeCellHeight(for: itemID)
          }
        }
      }
    }

    // MARK: - Layout & Self-Sizing

    func resolveLayout(forWidth width: CGFloat) -> PostRowLayout? {
      guard width > 0, let post, let payload, let environment else { return nil }
      if let cached = cachedLayout, abs(cachedLayoutWidth - width) < 0.25 {
        return cached
      }

      let display = environment.readingDisplay
      let prefs = environment.readingServices.preferences
      let scale = max(1, traitCollection.displayScale)
      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let translationSnapshot =
        cachedTranslationSnapshot
        ?? rowStateKey.flatMap { key in
          environment.postContext.rowState?.translation(for: key)
        }.map {
          PostTranslationSnapshot.resolve(
            post: post, expanded: false, previewOnly: false, focalTranslation: nil,
            preferences: prefs,
            translationSettings: environment.readingServices.translationSettings,
            translation: $0)
        }
      let shownBody = translationSnapshot?.shownBody ?? post.readingBody
      let showFullText = lastObservedTextExpanded
      let bookmarkRemoved = lastObservedBookmarkRemoved
      let isDeleting = lastObservedDeleting

      let input = PostRowLayoutInput(
        post: post,
        containerWidth: width,
        displayScale: scale,
        isRTL: isRTL,
        density: display.density,
        typography: display.typography,
        lineHeight: display.lineHeight,
        mediaSize: display.mediaSize,
        dynamicType: DynamicTypeSize(traitCollection.preferredContentSizeCategory) ?? .large,
        verticalSizeClassCompact: traitCollection.verticalSizeClass == .compact,
        showAuthorHandle: prefs?.showAuthorHandle != false,
        showVerificationBadge: prefs?.showVerificationBadge != false,
        countDisplay: prefs?.countDisplay ?? .compact,
        isPinned: payload.row.pinned,
        isDeleting: isDeleting,
        hasPostMenu: !post.readOnlyHistory,
        showFullText: showFullText,
        collapseLongPosts: prefs?.collapseLongPosts ?? true,
        postLineLimit: prefs?.postLineLimit ?? PostLineLimit.defaultValue,
        showMoreTitle: String(localized: "Show more"),
        shownBody: shownBody,
        hasTranslationControls: translationSnapshot?.hasTranslationControls ?? false,
        translationLineHeight: nil,
        bilingualBody: translationSnapshot?.bilingualTranslatedBody,
        mediaWarningMasked: false,
        mediaWarningHeight: nil,
        mediaAspectRatios: [],
        quoteShownBody: nil,
        quoteHasTranslationControls: false,
        quoteBilingualBody: nil,
        quoteShowFullText: false,
        quoteMediaAllowed: true,
        quoteMediaWarningMasked: false,
        cardHeight: nil,
        actionMeasurements: lastActionMeasurements,
        bookmarkRemovedVisible: bookmarkRemoved)

      let computed = PostRowLayoutCalculator.compute(input)
      cachedLayout = computed
      cachedLayoutWidth = width
      applyTextViews(from: computed, environment: environment)
      return computed
    }

    private func applyTextViews(from layout: PostRowLayout, environment: TimelineHostedEnvironment)
    {
      let accent = environment.readingDisplay.accent
      let linkColor = UIColor(accent)
      let openURL = environment.openURL

      if let bodyLayout = layout.bodyLayout {
        bodyTextView.isHidden = false
        bodyTextView.configure(
          layout: bodyLayout,
          inkColor: .label,
          linkColor: linkColor,
          accent: accent,
          accessibilityIdentifier: "timeline-post",
          showMoreTitle: bodyLayout.isTruncated ? String(localized: "Show more") : nil,
          showMoreIdentifier: bodyLayout.isTruncated ? "post-expand" : nil,
          onExpand: bodyLayout.isTruncated ? { [weak self] in self?.toggleFullText() } : nil,
          onOpenURL: { url in openURL(url) })
      } else {
        bodyTextView.isHidden = true
      }

      if layout.collapseButtonRect != nil {
        collapseButton.isHidden = false
        let title = String(localized: "Show less")
        collapseButton.titleSize = nil
        collapseButton.onPress = { [weak self] in self?.toggleFullText() }
        _ = collapseButton.setSymbol(nil, emphasized: false)
        if collapseButton.title(for: .normal) != title {
          collapseButton.setTitle(title, for: .normal)
          collapseButton.invalidateIntrinsicContentSize()
        }
        collapseButton.setTint(accent)
        collapseButton.accessibilityIdentifier = "post-expand"
        collapseButton.accessibilityLabel = title
      } else {
        collapseButton.isHidden = true
        collapseButton.onPress = nil
      }

      if let biLayout = layout.bilingualLayout {
        bilingualBarView.isHidden = false
        bilingualTextView.isHidden = false
        bilingualTextView.configure(
          layout: biLayout,
          inkColor: .label,
          linkColor: linkColor,
          accent: accent,
          accessibilityIdentifier: "post-bilingual-translation",
          onOpenURL: { url in openURL(url) })
      } else {
        bilingualBarView.isHidden = true
        bilingualTextView.isHidden = true
      }
    }

    override func preferredLayoutAttributesFitting(
      _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
      controller?.recordSelfSizingMeasurement()
      let targetWidth = layoutAttributes.size.width
      guard targetWidth > 0, let layout = resolveLayout(forWidth: targetWidth) else {
        return layoutAttributes
      }
      let attrs = layoutAttributes.copy() as? UICollectionViewLayoutAttributes ?? layoutAttributes
      attrs.size = CGSize(width: targetWidth, height: layout.totalHeight)
      return attrs
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let width = contentView.bounds.width
      guard width > 0, let layout = resolveLayout(forWidth: width) else { return }

      focusBackgroundView.frame = contentView.bounds
      if let rect = layout.pinnedRect { pinnedLabel.frame = rect }
      if let rect = layout.repostedByRect { repostedByButton.frame = rect }
      if let rect = layout.avatarRect { avatarButton.frame = rect }
      if let rect = layout.deletingRect { deletingInlineView.frame = rect }
      if let rect = layout.headerRowRect { headerView.frame = rect }
      if let rect = layout.headerMenuRect { headerMenuButton.frame = rect }
      if let rect = layout.replyingToRect { replyingToLabel.frame = rect }
      if let rect = layout.translationHitRect { translationRowView.frame = rect }
      if let rect = layout.bodyRect { bodyTextView.frame = rect }
      if let rect = layout.collapseButtonRect {
        let size = collapseButton.intrinsicContentSize
        let x = layout.isRTL ? (rect.maxX - size.width) : rect.minX
        collapseButton.frame = CGRect(x: x, y: rect.minY, width: size.width, height: size.height)
      }
      if let rect = layout.bilingualBarRect { bilingualBarView.frame = rect }
      if let rect = layout.bilingualTextRect { bilingualTextView.frame = rect }
      if let rect = layout.actionBarFrame {
        actionBarView.frame = rect
        actionBarView.applyLayout(
          itemFrames: layout.actionItemFrames,
          overflowsHorizontally: layout.actionBarOverflowsHorizontally,
          contentWidth: layout.actionBarContentWidth)
      }
      if let rect = layout.bookmarkRemovedRect { bookmarkRemovedLabel.frame = rect }
      dividerView.frame = layout.dividerRect

      if !deletingOverlayView.isHidden {
        let labelSize = deletingOverlayLabel.sizeThatFits(CGSize(width: 200, height: 40))
        let spinnerSize = deletingSpinner.intrinsicContentSize
        let pad: CGFloat = 16
        let boxW = max(labelSize.width, spinnerSize.width) + pad * 2
        let boxH = spinnerSize.height + 8 + labelSize.height + pad * 2
        deletingOverlayView.frame = CGRect(
          x: (contentView.bounds.width - boxW) / 2,
          y: (contentView.bounds.height - boxH) / 2,
          width: boxW, height: boxH)
        deletingSpinner.frame = CGRect(
          x: (boxW - spinnerSize.width) / 2, y: pad,
          width: spinnerSize.width, height: spinnerSize.height)
        deletingOverlayLabel.frame = CGRect(
          x: (boxW - labelSize.width) / 2, y: pad + spinnerSize.height + 8,
          width: labelSize.width, height: labelSize.height)
      }
    }

    // MARK: - Reuse

    override func prepareForReuse() {
      super.prepareForReuse()
      reuseGeneration &+= 1
      feedbackRestoreTask?.cancel()
      feedbackRestoreTask = nil
      endExposureImmediately()
      suspendActiveTranslation()
      NativeRelativeDateTicker.shared.unsubscribe(self)

      boundItemID = nil
      configuredEnvironmentGeneration = 0
      payload = nil
      post = nil
      occurrence = nil
      dependencies = nil
      environment = nil
      rowStateKey = nil
      feedbackContext = nil
      previousBookmarked = nil
      activeTranslationModel = nil
      cachedTranslationSnapshot = nil
      lastObservedTextExpanded = false
      lastObservedTranslationState = .idle
      lastObservedBookmarkRemoved = false
      lastObservedDeleting = false
      lastActionMeasurements = []
      cachedLayout = nil
      cachedLayoutWidth = 0
      isDisplayed = false
      isHalfVisible = false
      isTenthVisible = false

      focusBackgroundView.backgroundColor = .clear
      pinnedLabel.isHidden = true
      repostedByButton.prepareForReuse()
      repostedByButton.isHidden = true
      avatarButton.prepareForReuse()
      avatarButton.isHidden = true
      headerView.prepareForReuse()
      headerView.isHidden = true
      headerMenuButton.isHidden = true
      replyingToLabel.isHidden = true
      translationRowView.prepareForReuse()
      translationRowView.isHidden = true
      bodyTextView.prepareForReuse()
      bodyTextView.isHidden = true
      collapseButton.prepareForReuse()
      collapseButton.isHidden = true
      bilingualBarView.isHidden = true
      bilingualTextView.prepareForReuse()
      bilingualTextView.isHidden = true
      actionBarView.prepareForReuse()
      actionBarView.isHidden = true
      bookmarkRemovedLabel.isHidden = true
      deletingInlineView.isHidden = true
      deletingOverlayView.isHidden = true
      deletingSpinner.stopAnimating()
      contentView.isUserInteractionEnabled = true
    }
  }
#endif
