#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLinks
  import RoostMedia
  import SwiftUI
  import UIKit

  extension TimelineNativePostCell {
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
            post: post, expanded: false, previewOnly: false,
            focalTranslation: environment.postContext.focalPostTranslation,
            preferences: prefs,
            translationSettings: environment.readingServices.translationSettings,
            translation: $0)
        }
      let shownBody = translationSnapshot?.shownBody ?? post.readingBody
      let showFullText = lastObservedTextExpanded
      let bookmarkRemoved = lastObservedBookmarkRemoved
      let isDeleting = lastObservedDeleting

      let mediaLayout = environment.readingServices.mediaLayout
      let mediaAccess = post.mediaAccess(
        settings: environment.readingServices.sensitiveMediaSettings?.settings(for: post.owner),
        revealed: lastObservedMediaWarningRevealed)
      let mediaWarningMasked =
        !post.media.isEmpty && mediaAccess.isMasked && mediaAccess.warning != nil
      let mediaAllowed = !post.media.isEmpty && mediaAccess.isAllowed
      let hasAvatar = post.available && post.author != nil
      let contentW = PostRowMetrics.contentWidth(
        containerWidth: width, hasAvatarColumn: hasAvatar, density: display.density)
      let mediaWarningHeight: CGFloat? =
        mediaWarningMasked ? mediaView?.measuredWarningHeight(forWidth: contentW) : nil
      let mediaRatios: [CGFloat?] =
        mediaAllowed
        ? resolvedMediaAspectRatios(post: post, mediaLayout: mediaLayout)
        : []

      let quoteShownBody: ReadingBody? =
        cachedQuoteTranslationSnapshot?.displayedBody
        ?? post.quote.flatMap { quote in
          quote.text.map { ReadingBody(text: $0, script: quote.script ?? TextScript($0)) }
        }
      let quoteHasTranslationControls =
        cachedQuoteTranslationSnapshot?.hasTranslationControls ?? false
      let quoteTranslationHasAction: Bool = {
        guard let snap = cachedQuoteTranslationSnapshot, snap.hasTranslationControls else {
          return false
        }
        switch snap.displayState {
        case .translating, .unavailable: return false
        case .failed: return true
        case .idle, .translated: return snap.shownTranslation != nil || snap.canTranslate
        }
      }()
      let quoteBilingualBody = cachedQuoteTranslationSnapshot?.bilingualTranslatedBody
      let quoteShowFullText = lastObservedQuoteExpanded
      let quoteMediaAllowed = lastObservedQuoteMediaAllowed
      let quoteMediaWarningMasked = lastObservedQuoteMediaWarningMasked

      let cardHeight: CGFloat? =
        if let linkCardView, !linkCardView.isHidden {
          linkCardView.measuredHeight(forWidth: contentW)
        } else {
          nil
        }

      lastActionMeasurements = actionBarView.fit(width: contentW)

      let input = PostRowLayoutInput(
        post: post,
        containerWidth: width,
        displayScale: scale,
        isRTL: isRTL,
        density: display.density,
        typography: display.typography,
        lineHeight: display.lineHeight,
        mediaSize: display.mediaSize,
        verticalSizeClassCompact: traitCollection.verticalSizeClass == .compact,
        showAuthorHandle: prefs?.showAuthorHandle != false,
        showVerificationBadge: prefs?.showVerificationBadge != false,
        showsReplyingTo: showsReplyingTo(post),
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
        headerTranslation: translationSnapshot.flatMap {
          PostHeaderTranslation.resolve($0, locale: .current)
        },
        translationLineHeight: nil,
        bilingualBody: translationSnapshot?.bilingualTranslatedBody,
        mediaWarningMasked: mediaWarningMasked,
        mediaAllowed: mediaAllowed,
        mediaWarningHeight: mediaWarningHeight,
        mediaAspectRatios: mediaRatios,
        quoteShownBody: quoteShownBody,
        quoteHasTranslationControls: quoteHasTranslationControls,
        quoteHeaderTranslation: cachedQuoteTranslationSnapshot.flatMap {
          PostHeaderTranslation.resolve($0, locale: .current)
        },
        quoteTranslationHasAction: quoteTranslationHasAction,
        quoteBilingualBody: quoteBilingualBody,
        quoteShowFullText: quoteShowFullText,
        quoteMediaAllowed: quoteMediaAllowed,
        quoteMediaWarningMasked: quoteMediaWarningMasked,
        cardHeight: cardHeight,
        actionMeasurements: lastActionMeasurements,
        bookmarkRemovedVisible: bookmarkRemoved)

      let computed = PostRowLayoutCalculator.compute(input)
      cachedLayout = computed
      cachedLayoutWidth = width
      applyTextViews(from: computed, environment: environment)
      return computed
    }

    func applyTextViews(from layout: PostRowLayout, environment: TimelineHostedEnvironment) {
      let link = environment.readingDisplay.link
      let linkColor = UIColor(link)
      let openURL = environment.openURL

      if let bodyLayout = layout.bodyLayout {
        bodyTextView.isHidden = false
        bodyTextView.configure(
          layout: bodyLayout,
          inkColor: .label,
          linkColor: linkColor,
          tint: link,
          accessibilityIdentifier: "timeline-post",
          showMoreTitle: bodyLayout.isTruncated ? String(localized: "Show more") : nil,
          showMoreIdentifier: bodyLayout.isTruncated ? "post-expand" : nil,
          onExpand: bodyLayout.isTruncated ? { [weak self] in self?.toggleFullText() } : nil,
          preferences: environment.readingServices.preferences,
          onOpenURL: { url in openURL(url) })
      } else {
        bodyTextView.isHidden = true
      }

      if layout.collapseButtonRect != nil {
        collapseButton.isHidden = false
        let title = String(localized: "Show less")
        // "Show less" reads at the text's size, as "Show more" at its end does.
        collapseButton.titleSize = environment.readingDisplay.typography.bodySize
        collapseButton.onPress = { [weak self] in self?.toggleFullText() }
        _ = collapseButton.setSymbol(nil, emphasized: false)
        if collapseButton.title(for: .normal) != title {
          collapseButton.setTitle(title, for: .normal)
          collapseButton.invalidateIntrinsicContentSize()
        }
        collapseButton.setTint(link)
        collapseButton.accessibilityIdentifier = "post-expand"
        collapseButton.accessibilityLabel = title
      } else {
        collapseButton.isHidden = true
        collapseButton.onPress = nil
        collapseButton.accessibilityIdentifier = nil
      }

      if let biLayout = layout.bilingualLayout {
        bilingualBarView.isHidden = false
        bilingualTextView.isHidden = false
        bilingualTextView.configure(
          layout: biLayout,
          inkColor: .label,
          linkColor: linkColor,
          tint: link,
          accessibilityIdentifier: "post-bilingual-translation",
          preferences: environment.readingServices.preferences,
          onOpenURL: { url in openURL(url) })
      } else {
        bilingualBarView.isHidden = true
        bilingualTextView.isHidden = true
      }

      if let post, let quote = post.quote, let quoteLayout = layout.quoteLayout, let dependencies {
        let card = ensureQuoteCardView()
        card.isHidden = false
        card.configure(
          quote: quote,
          owner: post.owner,
          quoteLayout: quoteLayout,
          translationSnapshot: cachedQuoteTranslationSnapshot,
          mediaAllowed: lastObservedQuoteMediaAllowed,
          mediaWarningMasked: lastObservedQuoteMediaWarningMasked,
          availableWidth: layout.contentWidth,
          scale: max(1, traitCollection.displayScale),
          isRTL: layout.isRTL,
          locale: Locale.current,
          dependencies: dependencies,
          environment: environment,
          callbacks: NativePostQuoteCardView.Callbacks(
            openQuote: { [weak self] id in
              self?.environment?.openRoute?.open(.post(id))
            },
            openURL: { url in openURL(url) },
            toggleExpand: { [weak self] in self?.toggleQuoteFullText() },
            toggleTranslation: { [weak self] in self?.toggleQuoteTranslation() },
            retryTranslation: { [weak self] in self?.retryQuoteTranslation() },
            retranslate: { [weak self] in self?.retranslateQuote() },
            openTranslationSettings: { [weak self] in
              self?.environment?.openRoute?.open(.setting(.translation))
            }))
      } else {
        quoteCardView?.prepareForReuse()
        quoteCardView?.isHidden = true
      }
    }

    // MARK: - Native Link Card Section

    func ensureLinkCardView() -> NativePostLinkCardView {
      if let existing = linkCardView { return existing }
      let created = NativePostLinkCardView()
      created.isHidden = true
      contentView.insertSubview(created, belowSubview: actionBarView)
      linkCardView = created
      return created
    }

    func syncObservableLinkCardSection(
      post: PostRowModel,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment
    ) -> Bool {
      guard let card = post.card, let destination = PostCardGeometry.visibleLinkURL(card) else {
        linkCardView?.prepareForReuse()
        linkCardView?.isHidden = true
        let had = lastObservedCardAspect != nil
        lastObservedCardAspect = nil
        return had
      }

      let mediaLayout = environment.readingServices.mediaLayout
      let lockedAspect: CGFloat? = card.image.flatMap { img in
        (try? ImageVariantResolver.resolve(img.url)).flatMap {
          mediaLayout?.aspectRatio(for: $0.identity, account: post.owner.id)
        }
      }
      let aspectChanged = lockedAspect != lastObservedCardAspect
      lastObservedCardAspect = lockedAspect

      let display = environment.readingDisplay
      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      let scale = max(1, traitCollection.displayScale)
      let hasAvatar = post.available && post.author != nil
      let containerW =
        environment.postContext.timelineContainerWidth
        ?? (bounds.width > 0 ? bounds.width : PostRowMetrics.fallbackContentWidth)
      let columnW = PostRowMetrics.contentWidth(
        containerWidth: containerW, hasAvatarColumn: hasAvatar, density: display.density)

      let cardView = ensureLinkCardView()
      cardView.isHidden = false
      cardView.configure(
        card: card,
        destination: destination,
        compact: post.quote != nil,
        owner: post.owner,
        availableWidth: columnW,
        scale: scale,
        isRTL: isRTL,
        dependencies: dependencies,
        environment: environment,
        onOpenURL: { [weak self] url in
          guard let self, let env = self.environment else { return }
          if env.readingServices.audioSpaceCoordinator?.isAvailable == true,
            case .route(let route) = LinkResolver.resolve(url)
          {
            switch route {
            case .space, .broadcast:
              env.openRoute?.open(route)
              return
            default:
              break
            }
          }
          env.openURL(url)
        },
        onDecodedAspectRatioChanged: { [weak self] in
          self?.invalidateLayoutAndRequestResize()
        })

      return aspectChanged
    }

    // MARK: - Native Quote Card Section

    func ensureQuoteCardView() -> NativePostQuoteCardView {
      if let existing = quoteCardView { return existing }
      let created = NativePostQuoteCardView()
      created.isHidden = true
      contentView.insertSubview(created, belowSubview: actionBarView)
      quoteCardView = created
      return created
    }

    func syncObservableQuoteSection(
      post: PostRowModel,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment
    ) -> Bool {
      guard let quote = post.quote, let quoteKey = quoteStateKey else {
        suspendActiveQuoteTranslation()
        activeQuoteTranslationModel = nil
        cachedQuoteTranslationSnapshot = nil
        quoteCardView?.prepareForReuse()
        quoteCardView?.isHidden = true
        let had =
          lastObservedQuoteExpanded || lastObservedQuoteTranslationState != .idle
          || !lastObservedQuoteMediaAllowed || lastObservedQuoteMediaWarningMasked
        lastObservedQuoteExpanded = false
        lastObservedQuoteTranslationState = .idle
        lastObservedQuoteMediaAllowed = true
        lastObservedQuoteMediaWarningMasked = false
        return had
      }

      let rowState = environment.postContext.rowState
      let expanded = rowState?.isTextExpanded(for: quoteKey) ?? false
      let model = rowState?.translation(for: quoteKey)
      if activeQuoteTranslationModel !== model {
        suspendActiveQuoteTranslation()
        activeQuoteTranslationModel = model
      }

      let snapshot: QuoteTranslationSnapshot? = model.map { model in
        let resolve = {
          QuoteTranslationSnapshot.resolve(
            quote: quote,
            owner: post.owner,
            previewOnly: false,
            history: post.readOnlyHistory,
            allowsAutomatic: post.allowsQuote(
              in: environment.postContext.focalPostTranslation,
              preferences: environment.readingServices.preferences),
            reply: post.isTranslationReply(in: environment.postContext.focalPostTranslation),
            preferences: environment.readingServices.preferences,
            translationSettings: environment.readingServices.translationSettings,
            translation: model)
        }
        let first = resolve()
        return model.adoptReadyTranslation(
          first.input, translator: environment.readingServices.postTranslator) ? resolve() : first
      }
      if let previous = cachedQuoteTranslationSnapshot, let snapshot,
        previous.shownTranslation != snapshot.shownTranslation
          || previous.displayState != snapshot.displayState
      {
        // As the post's own text does: the quote's text crossfades, its height changes at once.
        quoteCardView?.crossfadeNextDraw()
      }
      cachedQuoteTranslationSnapshot = snapshot

      if let model, let snapshot {
        syncQuoteTranslationLifecycle(model: model, snapshot: snapshot)
      }

      let access = quote.mediaAccess(
        settings: environment.readingServices.sensitiveMediaSettings?.settings(for: post.owner))
      let mediaAllowed = access.isAllowed
      let mediaWarningMasked = access.isMasked
      let currentState = model?.state ?? .idle

      let changed =
        expanded != lastObservedQuoteExpanded
        || currentState != lastObservedQuoteTranslationState
        || mediaAllowed != lastObservedQuoteMediaAllowed
        || mediaWarningMasked != lastObservedQuoteMediaWarningMasked

      lastObservedQuoteExpanded = expanded
      lastObservedQuoteTranslationState = currentState
      lastObservedQuoteMediaAllowed = mediaAllowed
      lastObservedQuoteMediaWarningMasked = mediaWarningMasked
      return changed
    }

    func syncQuoteTranslationLifecycle(
      model: PostTranslationModel, snapshot: QuoteTranslationSnapshot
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

      if current != lastQuoteTranslationInput {
        lastQuoteTranslationInput = current
        model.update(current)
        quoteTranslationAutoTask?.cancel()
        if current.automatic || current.pendingLanguageCheck != nil {
          let token = reuseGeneration
          quoteTranslationAutoTask = Task { @MainActor [weak self] in
            await model.runAutomaticLifecycle(for: current)
            guard let self, !Task.isCancelled, self.reuseGeneration == token else { return }
            self.setNeedsUpdateProperties()
          }
        }
      }

      let attemptID = model.attempt?.id
      if attemptID != lastQuoteTranslationAttemptID {
        lastQuoteTranslationAttemptID = attemptID
        quoteTranslationRunTask?.cancel()
        if attemptID != nil {
          let translator = environment.readingServices.postTranslator
          let token = reuseGeneration
          quoteTranslationRunTask = Task { @MainActor [weak self] in
            await model.run(using: translator)
            guard let self, !Task.isCancelled, self.reuseGeneration == token else { return }
            self.setNeedsUpdateProperties()
          }
        }
      }
    }

    func suspendActiveQuoteTranslation() {
      quoteTranslationAutoTask?.cancel()
      quoteTranslationAutoTask = nil
      quoteTranslationRunTask?.cancel()
      quoteTranslationRunTask = nil
      lastQuoteTranslationInput = nil
      lastQuoteTranslationAttemptID = nil
      activeQuoteTranslationModel?.suspend()
    }

    func toggleQuoteFullText() {
      guard let quoteStateKey, let rowState = environment?.postContext.rowState else { return }
      let next = !rowState.isTextExpanded(for: quoteStateKey)
      rowState.setTextExpanded(next, for: quoteStateKey)
      setNeedsUpdateProperties()
    }

    func toggleQuoteTranslation() {
      guard let post, let quote = post.quote, let environment,
        let model = activeQuoteTranslationModel
      else { return }
      let asked = QuoteTranslationSnapshot.askedInput(
        quote: quote, owner: post.owner, previewOnly: false, history: post.readOnlyHistory,
        allowsAutomatic: post.allowsQuote(
          in: environment.postContext.focalPostTranslation,
          preferences: environment.readingServices.preferences),
        reply: post.isTranslationReply(in: environment.postContext.focalPostTranslation),
        preferences: environment.readingServices.preferences,
        translationSettings: environment.readingServices.translationSettings,
        translation: model)
      model.toggle(asked)
      setNeedsUpdateProperties()
    }

    func retryQuoteTranslation() {
      guard let post, let quote = post.quote, let environment,
        let model = activeQuoteTranslationModel
      else { return }
      let asked = QuoteTranslationSnapshot.askedInput(
        quote: quote, owner: post.owner, previewOnly: false, history: post.readOnlyHistory,
        allowsAutomatic: post.allowsQuote(
          in: environment.postContext.focalPostTranslation,
          preferences: environment.readingServices.preferences),
        reply: post.isTranslationReply(in: environment.postContext.focalPostTranslation),
        preferences: environment.readingServices.preferences,
        translationSettings: environment.readingServices.translationSettings,
        translation: model)
      model.retry(asked)
      setNeedsUpdateProperties()
    }

    func retranslateQuote() {
      guard let post, let quote = post.quote, let environment,
        let model = activeQuoteTranslationModel
      else { return }
      let asked = QuoteTranslationSnapshot.askedInput(
        quote: quote, owner: post.owner, previewOnly: false, history: post.readOnlyHistory,
        allowsAutomatic: post.allowsQuote(
          in: environment.postContext.focalPostTranslation,
          preferences: environment.readingServices.preferences),
        reply: post.isTranslationReply(in: environment.postContext.focalPostTranslation),
        preferences: environment.readingServices.preferences,
        translationSettings: environment.readingServices.translationSettings,
        translation: model)
      model.retranslate(asked)
      setNeedsUpdateProperties()
    }
  }
#endif
