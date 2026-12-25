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
    var quoteStateKey: TimelineRowStateKey?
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
    var lastObservedMediaWarningRevealed = false
    var lastObservedMediaRatios: [CGFloat?] = []
    var quoteTranslationAutoTask: Task<Void, Never>?
    var quoteTranslationRunTask: Task<Void, Never>?
    var lastQuoteTranslationInput: PostTranslationInput?
    var lastQuoteTranslationAttemptID: UUID?
    var activeQuoteTranslationModel: PostTranslationModel?
    var cachedQuoteTranslationSnapshot: QuoteTranslationSnapshot?
    var lastObservedQuoteExpanded = false
    var lastObservedQuoteTranslationState: PostTranslationState = .idle
    var lastObservedQuoteMediaAllowed = true
    var lastObservedQuoteMediaWarningMasked = false
    var lastObservedCardAspect: CGFloat?
    var cachedTranslationSnapshot: PostTranslationSnapshot?
    var lastActionMeasurements: [PostRowLayout.ActionMeasurement] = []
    var cachedLayout: PostRowLayout?
    var cachedLayoutWidth: CGFloat = 0

    // MARK: - Reused Subviews

    private let focusBackgroundView = UIView()
    /// The quaternary fill while the row is pressed (`ReadingPress`); the list highlights a
    /// native row through `collectionView(_:shouldHighlightItemAt:)`, so a scroll cancels it.
    private let pressHighlightView = UIView()
    private let pinnedLine = NativeSocialContextControl()
    private let repostedByLine = NativeSocialContextControl()
    private let avatarButton = NativeAvatarButton()
    private let headerView = NativePostHeaderView()
    private let headerMenuButton = UIButton(type: .system)
    private let replyingToLabel = UILabel()
    private let translationRowView = NativePostTranslationRowView()
    /// The header line's translation control while the row has one (`PostHeaderTranslation`);
    /// `layoutSubviews` puts it on the header or leaves the translation line to show it.
    private var headerTranslation: PostHeaderTranslation?
    let bodyTextView = NativePostTextView()
    let collapseButton = BoundedPostControl()
    let bilingualBarView = UIView()
    let bilingualTextView = NativePostTextView()
    var mediaView: NativePostMediaView?
    var quoteCardView: NativePostQuoteCardView?
    var linkCardView: NativePostLinkCardView?
    let actionBarView = NativePostActionBarView()
    private let bookmarkRemovedLabel = UILabel()
    /// "Deleting…" with a spinner at the top of the content column, the row's one sign of a
    /// deletion under way, as `TimelinePostView` shows it.
    private let deletingInlineView = UILabel()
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
      quoteTranslationAutoTask?.cancel()
      quoteTranslationRunTask?.cancel()
      NativeRelativeDateTicker.shared.unsubscribe(self)
      endExposureImmediately()
    }

    private func setupSubviews() {
      focusBackgroundView.backgroundColor = .clear
      focusBackgroundView.isUserInteractionEnabled = false
      contentView.addSubview(focusBackgroundView)
      pressHighlightView.isUserInteractionEnabled = false
      contentView.addSubview(pressHighlightView)

      pinnedLine.isHidden = true
      contentView.addSubview(pinnedLine)

      repostedByLine.isHidden = true
      contentView.addSubview(repostedByLine)

      avatarButton.isHidden = true
      contentView.addSubview(avatarButton)

      headerView.isHidden = true
      contentView.addSubview(headerView)

      var menuConfig = UIButton.Configuration.plain()
      menuConfig.image = PostMenuUIKitBuilder.symbolImage("ellipsis")?
        .withConfiguration(
          UIImage.SymbolConfiguration(textStyle: PostRowMetrics.headerMenuSymbolUIStyle))
      menuConfig.baseForegroundColor = UIColor(PostActionBar.iconColor)
      // Centred in the target's top `headerMenuGlyph` points, as the SwiftUI menu's glyph is.
      menuConfig.contentInsets = NSDirectionalEdgeInsets(
        top: 0, leading: 0,
        bottom: PostRowMetrics.headerMenuHitSize - PostRowMetrics.headerMenuGlyph,
        trailing: PostRowMetrics.headerMenuOverhang)
      headerMenuButton.configuration = menuConfig
      headerMenuButton.showsMenuAsPrimaryAction = true
      headerMenuButton.accessibilityIdentifier = "feedback-menu"
      headerMenuButton.accessibilityLabel = String(localized: "More post actions")
      headerMenuButton.contentHorizontalAlignment = .trailing
      headerMenuButton.contentVerticalAlignment = .center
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

      bilingualBarView.layer.cornerRadius = PostRowMetrics.bilingualBarWidth / 2
      bilingualBarView.isUserInteractionEnabled = false
      bilingualBarView.isHidden = true
      contentView.addSubview(bilingualBarView)

      bilingualTextView.isHidden = true
      contentView.addSubview(bilingualTextView)

      actionBarView.isHidden = true
      contentView.addSubview(actionBarView)

      bookmarkRemovedLabel.textColor = .secondaryLabel
      bookmarkRemovedLabel.text = String(
        localized: "Bookmark removed. Refresh to update this list.")
      bookmarkRemovedLabel.accessibilityIdentifier = "bookmark-removed-notice"
      bookmarkRemovedLabel.isHidden = true
      contentView.addSubview(bookmarkRemovedLabel)

      deletingInlineView.textColor = .secondaryLabel
      deletingInlineView.text = String(localized: "Deleting…")
      deletingInlineView.accessibilityIdentifier = "post-deleting"
      deletingInlineView.isHidden = true
      contentView.addSubview(deletingInlineView)
      deletingSpinner.hidesWhenStopped = true
      contentView.addSubview(deletingSpinner)

      dividerView.backgroundColor = .separator
      dividerView.isUserInteractionEnabled = false
      contentView.addSubview(dividerView)

      // Keep body text above action bar so inline Show more / tail links win over overlapping edges.
      contentView.bringSubviewToFront(bodyTextView)
      contentView.bringSubviewToFront(bilingualTextView)
      contentView.bringSubviewToFront(headerMenuButton)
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
      self.quoteStateKey = post.quote.map {
        TimelineRowStateKey(item: stateItem, placement: .quote($0.id))
      }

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

      // Auto-reveal media warning under Debug diagnostics if requested
      if environment.readingDiagnostics.shouldAutoRevealMediaWarning {
        environment.postContext.rowState?.setMediaWarningRevealed(
          true, for: key, byReader: false)
      }

      // Track bookmark true -> false confirmation on Bookmarks timeline
      syncBookmarkRemovedState(for: post)

      applyStaticVisualConfiguration(
        payload: payload, post: post, dependencies: dependencies, environment: environment)
      cachedLayout = nil
      cachedLayoutWidth = 0
      cachedTranslationSnapshot = nil
      cachedQuoteTranslationSnapshot = nil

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

      let columnSpacing = ReadingLayout(display.density).columnSpacing
      if payload.row.pinned {
        pinnedLine.isHidden = false
        pinnedLine.configure(
          title: String(localized: "Pinned"), systemImage: "pin", identifier: "post-pinned",
          metadataSize: display.typography.metadataSize, columnSpacing: columnSpacing,
          isRTL: isRTL, onTap: nil)
      } else {
        pinnedLine.isHidden = true
      }

      if let repostedBy = post.repostedBy {
        repostedByLine.isHidden = false
        repostedByLine.configure(
          title: String(localized: "\(repostedBy) reposted"), systemImage: "arrow.2.squarepath",
          identifier: "post-reposted-by", metadataSize: display.typography.metadataSize,
          columnSpacing: columnSpacing, isRTL: isRTL, enabled: post.repostedByUser != nil
        ) { [weak self] in
          guard let user = self?.post?.repostedByUser else { return }
          self?.environment?.openRoute?.open(.user(.id(user)))
        }
      } else {
        repostedByLine.isHidden = true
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
        name: post.author?.name,
        verified: post.author?.verified == true && prefs?.showVerificationBadge != false,
        handle: prefs?.showAuthorHandle != false ? post.author?.username : nil,
        createdAt: post.readOnlyHistory ? nil : post.createdAt,
        typography: display.typography,
        hasHeaderMenu: hasPostMenu,
        isRTL: isRTL,
        locale: locale,
        onTapAuthor: post.author.map { author in
          { [weak self] in self?.environment?.openRoute?.open(.user(.id(author.id))) }
        })

      headerMenuButton.isHidden = !hasPostMenu

      if let handle = post.replyHandle, showsReplyingTo(post) {
        replyingToLabel.isHidden = false
        replyingToLabel.font = UIFont.systemFont(ofSize: display.typography.metadataSize)
        replyingToLabel.text = String(localized: "Replying to @\(handle)")
      } else {
        replyingToLabel.isHidden = true
      }

      bilingualBarView.backgroundColor = .tertiaryLabel

      if headerView.needsRelativeDateTicks || post.quote?.createdAt != nil {
        NativeRelativeDateTicker.shared.subscribe(self) { [weak self] in
          self?.headerView.refreshDateText()
          self?.quoteCardView?.refreshRelativeDate()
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
      // "Deleting…" stands where the actions were (`PostRowLayout`).
      actionBarView.alpha = isDeleting ? 0 : 1
      deletingInlineView.font = .systemFont(
        ofSize: environment.readingDisplay.typography.metadataSize)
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
        let resolve = {
          PostTranslationSnapshot.resolve(
            post: post,
            expanded: false,
            previewOnly: false,
            focalTranslation: environment.postContext.focalPostTranslation,
            preferences: environment.readingServices.preferences,
            translationSettings: environment.readingServices.translationSettings,
            translation: model)
        }
        let first = resolve()
        return model.adoptReadyTranslation(
          first.input, translator: environment.readingServices.postTranslator) ? resolve() : first
      }
      // A translation arriving or going swaps the text in place: it crossfades, while the row's
      // height changes at once (`applyRowHeightChange` keeps what is on screen in place).
      if !initialConfigure, let previous = cachedTranslationSnapshot,
        let translationSnapshot
      {
        if previous.shownTranslation != translationSnapshot.shownTranslation {
          for view in [bodyTextView, bilingualTextView, bilingualBarView] as [UIView] {
            view.crossfadeNextDraw()
          }
        }
        if previous.displayState != translationSnapshot.displayState {
          translationRowView.crossfadeNextDraw()
        }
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
      bookmarkRemovedLabel.font = .systemFont(
        ofSize: environment.readingDisplay.typography.metadataSize)

      let mediaStateChanged = syncObservableMediaSection(
        post: post, dependencies: dependencies, environment: environment, rowStateKey: rowStateKey)
      let quoteStateChanged = syncObservableQuoteSection(
        post: post, dependencies: dependencies, environment: environment)
      let cardStateChanged = syncObservableLinkCardSection(
        post: post, dependencies: dependencies, environment: environment)

      let layoutAffectingStateChanged =
        deletingChanged
        || showFullText != lastObservedTextExpanded
        || currentTranslationState != lastObservedTranslationState
        || showBookmarkRemoved != lastObservedBookmarkRemoved
        || mediaStateChanged
        || quoteStateChanged
        || cardStateChanged

      lastObservedTextExpanded = showFullText
      lastObservedTranslationState = currentTranslationState
      lastObservedBookmarkRemoved = showBookmarkRemoved

      // 4. Drive translation row & automatic lifecycle
      let display = environment.readingDisplay
      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let locale = Locale.current
      headerTranslation = translationSnapshot.flatMap {
        PostHeaderTranslation.resolve($0, locale: locale)
      }
      if let translationSnapshot, let translationModel {
        if translationSnapshot.hasTranslationControls {
          // Shown by `layoutSubviews` only when the layout keeps the translation off the header.
          setNeedsLayout()
          translationRowView.configure(
            snapshot: translationSnapshot,
            typography: display.typography,
            tint: display.link,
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
          countSize: display.typography.metadataSize,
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
        let line: ReadingLineAnchor? = {
          guard allowHeightInvalidation, let controller, controller.scrollPhase == .idle,
            !controller.restoreStateMachine.isUserInteracting
          else { return nil }
          let list = controller.collectionView
          return readingLine(at: list.contentOffset.y + list.adjustedContentInset.top - frame.minY)
        }()
        let oldHeight = cachedLayout?.totalHeight
        cachedLayout = nil
        cachedLayoutWidth = 0
        if allowHeightInvalidation, bounds.width > 0,
          let nextLayout = resolveLayout(forWidth: bounds.width)
        {
          setNeedsLayout()
          if let oldHeight, abs(nextLayout.totalHeight - oldHeight) > 0.5, let itemID = boundItemID
          {
            controller?.applyRowHeightChange(for: itemID)
          }
          if let itemID = boundItemID {
            controller?.preserveLineAfterChange(line, in: itemID)
          }
        }
      }
    }

    // MARK: - Self-Sizing & Frame Placement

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
      pressHighlightView.frame = contentView.bounds
      if let rect = layout.pinnedRect { pinnedLine.frame = rect }
      if let rect = layout.repostedByRect { repostedByLine.frame = rect }
      if let rect = layout.avatarRect { avatarButton.frame = rect }
      if let rect = layout.deletingRect {
        // The rect is already mirrored; the spinner leads in either direction.
        let spinner = deletingSpinner.intrinsicContentSize
        let lead = spinner.width + ReadingStyle.inlineGap
        deletingSpinner.frame = CGRect(
          x: layout.isRTL ? rect.maxX - spinner.width : rect.minX,
          y: rect.midY - spinner.height / 2, width: spinner.width, height: spinner.height)
        deletingInlineView.frame = CGRect(
          x: layout.isRTL ? rect.minX : rect.minX + lead, y: rect.minY,
          width: max(1, rect.width - lead), height: rect.height)
        deletingInlineView.textAlignment = layout.isRTL ? .right : .left
      }
      if let rect = layout.headerRowRect { headerView.frame = rect }
      headerView.setTranslation(
        layout.translationInHeader ? headerTranslation : nil,
        size: environment?.readingDisplay.typography.metadataSize
          ?? ReadingTypography().metadataSize,
        onAction: { [weak self] action in self?.performHeaderTranslation(action) })
      translationRowView.isHidden = layout.translationHitRect == nil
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
      if let rect = layout.cardRect, let linkCardView { linkCardView.frame = rect }
      if let rect = layout.mediaRect, let mediaView {
        mediaView.frame = rect
        mediaView.applyItemSizes(layout.mediaItemSizes)
      }
      if let rect = layout.quoteRect, let quoteLayout = layout.quoteLayout, let quoteCardView {
        quoteCardView.frame = rect
        quoteCardView.applyLayout(quoteLayout)
      }
      if let rect = layout.actionBarFrame {
        actionBarView.frame = rect
        actionBarView.applyLayout(
          itemFrames: layout.actionItemFrames,
          overflowsHorizontally: layout.actionBarOverflowsHorizontally,
          contentWidth: layout.actionBarContentWidth)
      }
      if let rect = layout.bookmarkRemovedRect { bookmarkRemovedLabel.frame = rect }
      dividerView.frame = layout.dividerRect
    }

    // MARK: - Reuse

    /// A native row holds one post, so only a post page's own replies drop the line.
    func showsReplyingTo(_ post: PostRowModel) -> Bool {
      let query = dependencies?.query
      return TimelineConversationLayout.showsReplyingTo(
        post, connection: .none,
        focalPostID: query?.timeline == .post ? query?.owner : nil)
    }

    override var isHighlighted: Bool {
      didSet {
        guard isHighlighted != oldValue else { return }
        ReadingPress.fill(pressHighlightView, pressed: isHighlighted)
      }
    }

    override func prepareForReuse() {
      super.prepareForReuse()
      clipsToBounds = false
      pressHighlightView.backgroundColor = .clear
      reuseGeneration &+= 1
      feedbackRestoreTask?.cancel()
      feedbackRestoreTask = nil
      endExposureImmediately()
      suspendActiveTranslation()
      suspendActiveQuoteTranslation()
      NativeRelativeDateTicker.shared.unsubscribe(self)

      boundItemID = nil
      configuredEnvironmentGeneration = 0
      payload = nil
      post = nil
      occurrence = nil
      dependencies = nil
      environment = nil
      rowStateKey = nil
      quoteStateKey = nil
      feedbackContext = nil
      previousBookmarked = nil
      activeTranslationModel = nil
      cachedTranslationSnapshot = nil
      activeQuoteTranslationModel = nil
      cachedQuoteTranslationSnapshot = nil
      lastObservedTextExpanded = false
      lastObservedTranslationState = .idle
      lastObservedBookmarkRemoved = false
      lastObservedDeleting = false
      lastObservedMediaWarningRevealed = false
      lastObservedMediaRatios = []
      lastObservedQuoteExpanded = false
      lastObservedQuoteTranslationState = .idle
      lastObservedQuoteMediaAllowed = true
      lastObservedQuoteMediaWarningMasked = false
      lastObservedCardAspect = nil
      lastActionMeasurements = []
      cachedLayout = nil
      cachedLayoutWidth = 0
      isDisplayed = false
      isHalfVisible = false
      isTenthVisible = false

      focusBackgroundView.backgroundColor = .clear
      pinnedLine.prepareForReuse()
      pinnedLine.isHidden = true
      repostedByLine.prepareForReuse()
      repostedByLine.isHidden = true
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
      mediaView?.prepareForReuse()
      mediaView?.isHidden = true
      quoteCardView?.prepareForReuse()
      quoteCardView?.isHidden = true
      linkCardView?.prepareForReuse()
      linkCardView?.isHidden = true
      actionBarView.prepareForReuse()
      actionBarView.isHidden = true
      actionBarView.alpha = 1
      bookmarkRemovedLabel.isHidden = true
      deletingInlineView.isHidden = true
      deletingSpinner.stopAnimating()
      contentView.isUserInteractionEnabled = true
    }
  }
#endif
