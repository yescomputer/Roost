#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  extension TimelineNativePostCell {
    // MARK: - Exposure & Translation Lifecycle

    func updateDisplayVisibility(displayed: Bool, fraction: CGFloat, exposureEnabled: Bool) {
      isDisplayed = displayed
      let nextHalf = displayed && fraction >= 0.5
      let nextTenth = displayed && fraction >= 0.1

      if !displayed {
        isHalfVisible = false
        isTenthVisible = false
        endExposureImmediately()
        suspendActiveTranslation()
        suspendActiveQuoteTranslation()
        mediaView?.endDisplay()
        return
      }

      isHalfVisible = nextHalf
      if let occ = occurrence, let deps = dependencies {
        let active = nextHalf && exposureEnabled
        if active != lastReportedExposureVisible || lastExposureOccurrence != occ
          || lastExposureRenderingID != deps.renderingID
        {
          if let oldOcc = lastExposureOccurrence, oldOcc != occ,
            let oldRender = lastExposureRenderingID
          {
            deps.model.endPost(slot: exposureSlot, occurrence: oldOcc, renderingID: oldRender)
          }
          lastReportedExposureVisible = active
          lastExposureOccurrence = occ
          lastExposureRenderingID = deps.renderingID
          deps.model.postVisibility(
            active, slot: exposureSlot, occurrence: occ, renderingID: deps.renderingID)
        }
      }

      if nextTenth != isTenthVisible {
        isTenthVisible = nextTenth
        if let model = activeTranslationModel, let post, let environment {
          let snapshot = PostTranslationSnapshot.resolve(
            post: post, expanded: false, previewOnly: false,
            focalTranslation: environment.postContext.focalPostTranslation,
            preferences: environment.readingServices.preferences,
            translationSettings: environment.readingServices.translationSettings,
            translation: model)
          // UIKit may have prepared the cell before the offscreen request finished.
          if nextTenth,
            model.adoptReadyTranslation(
              snapshot.input, translator: environment.readingServices.postTranslator)
          {
            setNeedsUpdateProperties()
          }
          syncTranslationLifecycle(model: model, snapshot: snapshot)
        }
        if let quoteModel = activeQuoteTranslationModel, let post, let quote = post.quote,
          let environment
        {
          let qSnapshot = QuoteTranslationSnapshot.resolve(
            quote: quote, owner: post.owner, previewOnly: false, history: post.readOnlyHistory,
            allowsAutomatic: post.allowsQuote(
              in: environment.postContext.focalPostTranslation,
              preferences: environment.readingServices.preferences),
            reply: post.isTranslationReply(in: environment.postContext.focalPostTranslation),
            preferences: environment.readingServices.preferences,
            translationSettings: environment.readingServices.translationSettings,
            translation: quoteModel)
          if nextTenth,
            quoteModel.adoptReadyTranslation(
              qSnapshot.input, translator: environment.readingServices.postTranslator)
          {
            setNeedsUpdateProperties()
          }
          syncQuoteTranslationLifecycle(model: quoteModel, snapshot: qSnapshot)
        }
      }
    }

    func endDisplay() {
      updateDisplayVisibility(displayed: false, fraction: 0, exposureEnabled: false)
    }

    func endExposureImmediately() {
      if let occ = lastExposureOccurrence, let render = lastExposureRenderingID,
        let model = dependencies?.model
      {
        model.endPost(slot: exposureSlot, occurrence: occ, renderingID: render)
      }
      lastReportedExposureVisible = false
      lastExposureOccurrence = nil
      lastExposureRenderingID = nil
    }

    func syncTranslationLifecycle(
      model: PostTranslationModel, snapshot: PostTranslationSnapshot
    ) {
      guard let environment else { return }
      let exposureEnabled =
        environment.timelinePageVisible && !environment.timelineOverlayPresented
      let active =
        snapshot.input.active && isTenthVisible && exposureEnabled
        && environment.scenePhase == .active
      let current = PostTranslationInput(
        request: snapshot.input.request,
        embedded: snapshot.input.embedded,
        automatic: snapshot.input.automatic,
        eligible: snapshot.input.eligible,
        active: active,
        pendingLanguageCheck: snapshot.input.pendingLanguageCheck)

      if current != lastTranslationInput {
        lastTranslationInput = current
        model.update(current)
        translationAutoTask?.cancel()
        if current.automatic || current.pendingLanguageCheck != nil {
          let token = reuseGeneration
          translationAutoTask = Task { @MainActor [weak self] in
            await model.runAutomaticLifecycle(for: current)
            guard let self, !Task.isCancelled, self.reuseGeneration == token else { return }
            self.setNeedsUpdateProperties()
          }
        }
      }

      let attemptID = model.attempt?.id
      if attemptID != lastTranslationAttemptID {
        lastTranslationAttemptID = attemptID
        translationRunTask?.cancel()
        if attemptID != nil {
          let translator = environment.readingServices.postTranslator
          let token = reuseGeneration
          translationRunTask = Task { @MainActor [weak self] in
            await model.run(using: translator)
            guard let self, !Task.isCancelled, self.reuseGeneration == token else { return }
            self.setNeedsUpdateProperties()
          }
        }
      }
    }

    func suspendActiveTranslation() {
      translationAutoTask?.cancel()
      translationAutoTask = nil
      translationRunTask?.cancel()
      translationRunTask = nil
      lastTranslationInput = nil
      lastTranslationAttemptID = nil
      activeTranslationModel?.suspend()
    }

    // MARK: - Actions

    func toggleFullText() {
      guard let rowStateKey, let rowState = environment?.postContext.rowState else { return }
      let next = !rowState.isTextExpanded(for: rowStateKey)
      rowState.setTextExpanded(next, for: rowStateKey)
      setNeedsUpdateProperties()
    }

    func toggleTranslation() {
      guard let post, let environment, let model = activeTranslationModel else { return }
      let asked = PostTranslationSnapshot.askedInput(
        post: post, expanded: false, previewOnly: false,
        focalTranslation: environment.postContext.focalPostTranslation,
        preferences: environment.readingServices.preferences,
        translationSettings: environment.readingServices.translationSettings,
        translation: model)
      model.toggle(asked)
      setNeedsUpdateProperties()
    }

    func retryTranslation() {
      guard let post, let environment, let model = activeTranslationModel else { return }
      let asked = PostTranslationSnapshot.askedInput(
        post: post, expanded: false, previewOnly: false,
        focalTranslation: environment.postContext.focalPostTranslation,
        preferences: environment.readingServices.preferences,
        translationSettings: environment.readingServices.translationSettings,
        translation: model)
      model.retry(asked)
      setNeedsUpdateProperties()
    }

    func performHeaderTranslation(_ action: PostHeaderTranslation.Action) {
      switch action {
      case .toggle: toggleTranslation()
      case .retry: retryTranslation()
      case .settings: environment?.openRoute?.open(.setting(.translation))
      }
    }

    @objc func handleBackgroundTap() {
      guard let post, !post.readOnlyHistory, let id = post.id, let environment, let dependencies
      else { return }
      let mediaAllowed = post.mediaAccess(
        settings: environment.readingServices.sensitiveMediaSettings?.settings(for: post.owner),
        revealed: lastObservedMediaWarningRevealed
      ).isAllowed
      let colWidth = cachedLayout?.contentWidth ?? PostRowMetrics.fallbackContentWidth
      environment.readingServices.postDetailPreheat?.preheat(
        post, images: dependencies.images, environment: dependencies.mediaEnvironment,
        preference: environment.readingDisplay.imageQuality,
        mediaAllowed: mediaAllowed, availableWidth: colWidth,
        scale: max(1, traitCollection.displayScale))
      environment.openRoute?.open(.post(id))
    }

    // MARK: - Menu Builder (Shared PostMenuBuilder)

    func buildLiveMenuBundle(sourceView: UIView) -> (
      nodes: [PostMenuNode],
      onOpen: (() -> Void)?,
      perform: @MainActor (PostMenuAction) -> Void
    ) {
      guard let post, let environment, let dependencies else {
        return ([], nil, { _ in })
      }
      let actions = environment.postActions
      let services = environment.readingServices
      let translationModel = activeTranslationModel
      let translationSnapshot = translationModel.map {
        PostTranslationSnapshot.resolve(
          post: post, expanded: false, previewOnly: false,
          focalTranslation: environment.postContext.focalPostTranslation,
          preferences: services.preferences, translationSettings: services.translationSettings,
          translation: $0)
      }
      let conversation = post.conversation
      let muteAvailable =
        actions.native?.canMute == true && actions.native?.owner == post.owner
        && conversation != nil
      let muteState = conversation.flatMap { actions.native?.muteState($0) }
      let muteValue = muteAvailable ? actions.native?.muteValue(post) : nil
      let muteBusy = conversation.map { actions.native?.isBusy($0) == true } ?? false
      let feedbackState = feedbackContext.flatMap {
        actions.timelineFeedback?.state(at: $0.position)
      }
      let feedbackBusy =
        feedbackContext.map {
          actions.timelineFeedback?.isBusy($0.position) == true
        } ?? false

      let context = PostMenuContext(
        post: post,
        expanded: false,
        previewOnly: false,
        recommendationPosition: feedbackContext?.position,
        recommendationTree: feedbackContext?.tree,
        recommendationUncertain: feedbackState?.uncertain == true,
        recommendationBusy: feedbackBusy,
        shownTranslation: translationSnapshot?.shownTranslation,
        copyableFocalTranslation: translationSnapshot?.copyableFocalTranslation,
        canTranslate: translationSnapshot?.canTranslate ?? false,
        canExportPostImage: actions.exportPostImage != nil,
        canOpenInNewWindow: actions.postWindowOpener != nil,
        canCompose: actions.compose != nil,
        canOpenWithVideo: actions.compose?.openWithVideo != nil,
        canDeletePost: actions.deletePost != nil,
        editHistoryAvailable: actions.editHistoryAvailable,
        interactionDirectories: actions.interactionDirectories,
        canSaveMedia: services.mediaSaver != nil,
        sensitiveSettings: services.sensitiveMediaSettings?.settings(for: post.owner),
        canMuteConversation: muteAvailable,
        conversationMuteValue: muteValue,
        conversationMuteOutcome: muteState?.result?.outcome,
        conversationMuteBusy: muteBusy,
        hasAnalytics: actions.native?.analytics != nil,
        canReport: actions.reportPresentation != nil,
        managementTitle: actions.managementPresentation?.title(isRoot: post.replyTo == nil),
        hasHiddenReplies: actions.hiddenReplyPresentation != nil,
        managedConversationRoot: environment.postContext.managedConversationRoot,
        canOpenInBrowser: actions.browserOpener != nil)

      let nodes = PostMenuBuilder.build(context: context)
      let onOpen: (() -> Void)? =
        muteAvailable
        ? { [weak actionsNative = actions.native] in
          guard let actionsNative else { return }
          Task { await actionsNative.restoreMute(post) }
        }
        : nil

      return (
        nodes,
        onOpen,
        { [weak self, weak sourceView] action in
          guard let self else { return }
          self.performMenuAction(
            action, post: post, environment: environment, dependencies: dependencies,
            sourceView: sourceView ?? self.contentView)
        }
      )
    }

    private func performMenuAction(
      _ action: PostMenuAction,
      post: PostRowModel,
      environment: TimelineHostedEnvironment,
      dependencies: TimelineHostedCellDependencies,
      sourceView: UIView
    ) {
      let actions = environment.postActions
      let services = environment.readingServices
      switch action {
      case .shareVia(let url):
        controller?.presentShareSheet(url: url, sourceView: sourceView)
      case .copyLink(let url):
        ReadingClipboard.copy(url.absoluteString)
      case .shareAsImage(let exportTranslation):
        actions.exportPostImage?(post, translation: exportTranslation)
      case .openInNewWindow(let id, let owner):
        actions.postWindowOpener?.open(id, owner)
      case .reply(let id, let ctx):
        actions.compose?.open(.reply(id), ctx)
      case .quote(let id, let ctx):
        actions.compose?.open(.quote(id), ctx)
      case .saveMedia(let ids, let choice):
        guard let saver = services.mediaSaver, services.mediaOperations?.owner == post.owner else {
          return
        }
        let batch =
          services.mediaOperations?.batch(
            owner: post.owner, post: post.id, media: post.media, appearance: post.appearance)
          ?? MediaSaveBatch(
            owner: post.owner, media: post.media, post: post.id, appearance: post.appearance)
        for id in ids { batch.select(choice ?? .best, for: id) }
        batch.save(ids, using: saver)
        let presentation = MediaSavePresentation(
          owner: post.owner, media: post.media, batch: batch)
        if let feedback = actions.mediaSaveFeedback {
          feedback.show(presentation)
        } else {
          controller?.presentMediaSaveResults(
            presentation, saver: saver, images: dependencies.images,
            environment: dependencies.mediaEnvironment)
        }
      case .conversationMute(let muted, let retryUnknown):
        guard let native = actions.native else { return }
        Task { await native.changeMute(muted, post: post, retryUnknown: retryUnknown) }
      case .postAnalytics:
        guard let id = post.id, let source = actions.native?.analytics else { return }
        controller?.presentPostAnalytics(
          post: id, createdAt: post.createdAt, owner: post.owner, source: source,
          environment: environment)
      case .viewInteractionDirectory(let id, let dir):
        environment.openRoute?.open(.postInteractions(id, dir))
      case .editHistory(let latest):
        environment.openRoute?.open(.editHistory(latest))
      case .reportOnX(let id):
        actions.reportPresentation?.open(PostManagementTarget(owner: post.owner, post: id))
      case .postManagement(let id, let isRoot):
        actions.managementPresentation?.open(
          PostManagementRequest(
            target: PostManagementTarget(owner: post.owner, post: id), isRoot: isRoot))
      case .hiddenReplies(let id):
        environment.openRoute?.open(.hiddenReplies(id))
      case .manageReply(let root, let reply):
        actions.hiddenReplyPresentation?.open(
          HiddenReplyTarget(owner: post.owner, root: root, reply: reply))
      case .copyText(let text):
        ReadingClipboard.copy(text)
      case .copyTranslation(let translated):
        ReadingClipboard.copy(translated)
      case .retranslate:
        guard let model = activeTranslationModel else { return }
        let asked = PostTranslationSnapshot.askedInput(
          post: post, expanded: false, previewOnly: false,
          focalTranslation: environment.postContext.focalPostTranslation,
          preferences: services.preferences, translationSettings: services.translationSettings,
          translation: model)
        model.retranslate(asked)
        setNeedsUpdateProperties()
      case .postVideo(let source, let ctx):
        actions.compose?.openWithVideo?(source, ctx)
      case .openInBrowser(let url):
        actions.browserOpener?.open(url)
      case .feedback(let position, let key):
        guard let feedbackModel = actions.timelineFeedback else { return }
        Task { @MainActor [weak self] in
          await feedbackModel.perform(position, key: key)
          self?.setNeedsUpdateProperties()
        }
      case .deletePost:
        guard let deletePost = actions.deletePost, post.id != nil else { return }
        controller?.presentDeleteConfirmation(for: post, deletePost: deletePost)
      }
    }
  }

  // MARK: - Gesture, Context Menu & Drag Delegates

  extension TimelineNativePostCell: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch)
      -> Bool
    {
      var current: UIView? = touch.view
      while let view = current, view !== contentView {
        if view is UIControl { return false }
        if let quoteCardView, !quoteCardView.isHidden, view === quoteCardView,
          post?.quote?.id != nil
        {
          return false
        }
        if let linkCardView, !linkCardView.isHidden, view === linkCardView {
          return false
        }
        current = view.superview
      }
      return true
    }
    func invalidateLayoutAndRequestResize() {
      cachedLayout = nil
      cachedLayoutWidth = 0
      applyObservableProperties(allowHeightInvalidation: false, initialConfigure: false)
      setNeedsLayout()
      if let itemID = boundItemID {
        controller?.applyRowHeightChange(for: itemID)
      }
    }

    /// Applies a store-backed post update that changed ONLY interaction-bar fields (`counts`,
    /// `viewer`, `revision`) without reconfiguring author, body, media, or video playback.
    func applyInteractionOnlyPayloadUpdate(_ newPayload: TimelineListItemContent.RowPayload) {
      guard let child = newPayload.row.renderingChildren.first,
        case .post(let newPost) = child.child.content,
        let environment
      else { return }
      self.payload = newPayload
      self.post = newPost
      self.occurrence = child.occurrence
      let bookmarkNoticeChanged = syncBookmarkRemovedState(for: newPost)
      let actionSizeChanged = actionBarView.updateInteractiveStatesOnly(
        post: newPost,
        preferences: environment.readingServices.preferences,
        interactions: environment.postActions.interactions,
        confirmation: environment.readingServices.actionConfirmation,
        compose: environment.postActions.compose,
        locale: Locale.current)
      if actionSizeChanged {
        lastActionMeasurements = actionBarView.lastMeasurements
      }
      if actionSizeChanged || bookmarkNoticeChanged {
        invalidateLayoutAndRequestResize()
      }
    }

    @discardableResult
    func syncBookmarkRemovedState(for post: PostRowModel) -> Bool {
      guard let dependencies, dependencies.query.timeline == .bookmarks,
        let key = rowStateKey, let rowState = environment?.postContext.rowState
      else { return false }
      let currentBookmarked = post.viewer[.bookmarked]
      var changed = false
      if currentBookmarked == true {
        if rowState.isBookmarkRemoved(for: key) {
          rowState.setBookmarkRemoved(false, for: key)
          changed = true
        }
      } else if previousBookmarked == true && currentBookmarked == false {
        if !rowState.isBookmarkRemoved(for: key) {
          rowState.setBookmarkRemoved(true, for: key)
          changed = true
        }
      }
      previousBookmarked = currentBookmarked
      return changed
    }

    // MARK: - Native Media Section Wiring

    func ensureMediaView() -> NativePostMediaView {
      if let existing = mediaView { return existing }
      let created = NativePostMediaView()
      created.isHidden = true
      contentView.insertSubview(created, belowSubview: actionBarView)
      mediaView = created
      return created
    }

    func resolvedMediaAspectRatios(post: PostRowModel, mediaLayout: MediaLayoutModel?) -> [CGFloat?]
    {
      post.media.map { media in
        if let w = media.width, let h = media.height, w > 0, h > 0 {
          return CGFloat(w) / CGFloat(h)
        }
        if let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) {
          return mediaLayout?.aspectRatio(for: resource.identity, account: post.owner.id)
        }
        return nil
      }
    }

    func syncObservableMediaSection(
      post: PostRowModel,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment,
      rowStateKey: TimelineRowStateKey
    ) -> Bool {
      guard !post.media.isEmpty, let payload, let boundItemID,
        let child = payload.row.children.first
      else {
        mediaView?.prepareForReuse()
        mediaView?.isHidden = true
        let had = lastObservedMediaWarningRevealed || !lastObservedMediaRatios.isEmpty
        lastObservedMediaWarningRevealed = false
        lastObservedMediaRatios = []
        return had
      }

      let rowState = environment.postContext.rowState
      let revealed = rowState?.isMediaWarningRevealed(for: rowStateKey) ?? false
      let mediaLayout = environment.readingServices.mediaLayout
      let ratios = resolvedMediaAspectRatios(post: post, mediaLayout: mediaLayout)

      let revealedChanged = revealed != lastObservedMediaWarningRevealed
      let ratiosChanged = ratios != lastObservedMediaRatios
      lastObservedMediaWarningRevealed = revealed
      lastObservedMediaRatios = ratios

      let access = post.mediaAccess(
        settings: environment.readingServices.sensitiveMediaSettings?.settings(for: post.owner),
        revealed: revealed)
      let display = environment.readingDisplay
      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let scale = max(1, traitCollection.displayScale)
      let hasAvatar = post.available && post.author != nil
      let containerW =
        environment.postContext.timelineContainerWidth
        ?? (bounds.width > 0 ? bounds.width : PostRowMetrics.fallbackContentWidth)
      let columnW = PostRowMetrics.contentWidth(
        containerWidth: containerW, hasAvatarColumn: hasAvatar, density: display.density)

      if access.isMasked, let warning = access.warning {
        let view = ensureMediaView()
        view.isHidden = false
        view.configureWarningMask(
          warning: warning, typography: display.typography, accent: display.link, isRTL: isRTL
        ) { [weak self] in
          guard let self, let key = self.rowStateKey else { return }
          self.environment?.postContext.rowState?.setMediaWarningRevealed(true, for: key)
          self.setNeedsUpdateProperties()
        }
      } else if access.isAllowed {
        let view = ensureMediaView()
        view.isHidden = false
        let renderedID = payload.row.renderingChildren.first?.id
        let stateItem: TimelineRowStateKey.Item =
          renderedID == .focal
          ? .focal(dependencies.query, dependencies.account)
          : .entry(payload.row.id, child: child.id)
        view.configureMedia(
          post: post,
          itemID: boundItemID,
          entry: payload.row.id,
          childID: child.id,
          rowStateItem: stateItem,
          rowStateKey: rowStateKey,
          columnWidth: columnW,
          scale: scale,
          isRTL: isRTL,
          revealedMediaWarning: revealed,
          dependencies: dependencies,
          environment: environment,
          onOpenAltDescription: { [weak self] text, isImage in
            guard let self, let env = self.environment else { return }
            self.controller?.presentMediaDescription(
              description: text, isImage: isImage, environment: env)
          },
          onOpenPost: { [weak self] id in
            self?.environment?.openRoute?.open(.post(id))
          },
          onSaveMedia: { [weak self] media, selection in
            self?.saveSingleMedia(media, selection: selection)
          },
          onDecodedAspectRatioChanged: { [weak self] in
            self?.invalidateLayoutAndRequestResize()
          })
        view.syncExternalCarouselSelection()
      } else {
        mediaView?.prepareForReuse()
        mediaView?.isHidden = true
      }

      return revealedChanged || ratiosChanged
    }

    private func saveSingleMedia(_ media: Media, selection: MediaDownloadSelection) {
      guard let post, let environment, let dependencies else { return }
      let services = environment.readingServices
      let owns = services.mediaOperations == nil || services.mediaOperations?.owner == post.owner
      let access = post.mediaAccess(
        settings: services.sensitiveMediaSettings?.settings(for: post.owner), revealed: false)
      guard owns, !post.readOnlyHistory, let saver = services.mediaSaver,
        access.canRequestDownload(media)
      else { return }
      let collection = post.readingMedia
      let batch =
        services.mediaOperations?.batch(
          owner: post.owner, post: post.id, media: collection, appearance: post.appearance)
        ?? MediaSaveBatch(
          owner: post.owner, media: collection, post: post.id, appearance: post.appearance)
      batch.select(selection, for: media.id)
      batch.save([media.id], using: saver)
      let presentation = MediaSavePresentation(owner: post.owner, media: [media], batch: batch)
      if let feedback = environment.postActions.mediaSaveFeedback {
        feedback.show(presentation)
      } else {
        controller?.presentMediaSaveResults(
          presentation, saver: saver, images: dependencies.images,
          environment: dependencies.mediaEnvironment)
      }
    }
  }

  extension TimelineNativePostCell: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let post, !post.readOnlyHistory, let dependencies, let environment else { return nil }
      // Let link hit controls, action buttons, or media tiles handle their own context menus.
      if let hit = contentView.hitTest(location, with: nil) {
        if hit is PostTextLinkHitControl || hit is NativePlainActionItem
          || hit is NativePostTranslationRowView || hit is NativeHeaderTranslationControl
        {
          return nil
        }
        if let mediaView, !mediaView.isHidden, hit.isDescendant(of: mediaView) {
          return nil
        }
      }
      let contentW = cachedLayout?.contentWidth ?? PostRowMetrics.fallbackContentWidth
      let previewWidth = min(440, contentW + ReadingStyle.avatar + 48)
      let pageBg = environment.readingDisplay.pageBackground
      let rowState = environment.postContext.rowState
      let rowStateItem = rowStateKey?.item

      return UIContextMenuConfiguration(
        identifier: nil,
        previewProvider: {
          let previewView = TimelinePostView(
            post: post,
            images: dependencies.images,
            environment: dependencies.mediaEnvironment,
            previewOnly: true,
            vividPreview: true,
            mirrorsRow: true,
            openMedia: { _, _ in },
            rowStateItem: rowStateItem
          )
          .padding(16)
          .frame(width: previewWidth, alignment: .leading)
          .background(pageBg.map(AnyShapeStyle.init) ?? AnyShapeStyle(.background))
          .environment(\.readingDisplay, environment.readingDisplay)
          .environment(\.readingServices, environment.readingServices)
          .environment(\.postActions, environment.postActions)
          // The row's own state, so a translated row previews translated.
          .transformEnvironment(\.postContext) { $0.rowState = rowState }
          let host = UIHostingController(rootView: previewView)
          host.safeAreaRegions = []
          let fitted = host.sizeThatFits(
            in: CGSize(width: previewWidth, height: .greatestFiniteMagnitude))
          host.preferredContentSize = CGSize(width: previewWidth, height: fitted.height)
          return host
        },
        actionProvider: { [weak self] _ in
          guard let self else { return nil }
          let bundle = self.buildLiveMenuBundle(sourceView: self.contentView)
          bundle.onOpen?()
          return PostMenuUIKitBuilder.makeMenu(nodes: bundle.nodes, perform: bundle.perform)
        })
    }
  }

  extension TimelineNativePostCell: UIDragInteractionDelegate {
    func dragInteraction(
      _ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession
    ) -> [UIDragItem] {
      guard let post, !lastObservedDeleting, let url = post.draggingLink else { return [] }
      return [UIDragItem(itemProvider: NSItemProvider(object: url as NSURL))]
    }
  }
#endif
