#if canImport(UIKit)
  import Combine
  import RoostApplication
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI
  import UIKit

  extension ReadingShell {
    func noticeLifecycle<Content: View>(_ content: Content) -> some View {
      content
        .onChange(of: account) {
          notices.clear()
        }
        .onChange(of: features.cachedPublishing?.unsentModel(owner: account)?.localCopyResult) {
          guard navigation.account == account, accountVisible,
            service.current?.accounts.contains(where: {
              $0.reference == account && $0.status == .ready
            }) == true,
            let result = features.cachedPublishing?.unsentModel(owner: account)?.localCopyResult
          else { return }
          notices.resultNotice = PostResultNotice(
            localCopy: result, owner: account, tab: navigation.selectedTab)
        }
        .onChange(of: features.cachedPublishing?.unsentModel(owner: account)?.last) {
          guard navigation.account == account, accountVisible,
            service.current?.accounts.contains(where: {
              $0.reference == account && $0.status == .ready
            }) == true,
            let snapshot = features.cachedPublishing?.unsentModel(owner: account)?.last,
            let notice = PostResultNotice(
              unsent: snapshot, owner: account, tab: navigation.selectedTab)
          else { return }
          notices.resultNotice = notice
        }
        .modifier(
          PostResultNoticeLifecycle(
            notices: notices, navigation: navigation, draftsPresented: router.browsingDrafts != nil)
        )
    }
    /// Builds this pass's action handlers with explicit context captures (never `self` or
    /// `actions`); `ShellActionsAnchor` retains the object for the view tree's lifetime while
    /// `actions` keeps only a weak reference to it.
    func makeActionHandlers() -> ShellActions.Handlers {
      let account = self.account
      let service = self.service
      let features = self.features
      let navigation = self.navigation
      let router = self.router
      let notices = self.notices
      let browser = self.browser
      let actionConfirmation = self.actionConfirmation
      let scenePhase = self.scenePhase
      return ShellActions.Handlers(
        compose: { target, context in
          let publishing = features.availability.canPublish ? features.publishing.coordinator : nil
          let presentation = ComposerPresentation(
            model: ComposerModel(
              owner: account, draft: Draft(owner: account.id, target: target, text: ""),
              context: context, drafts: features.drafts.store,
              attachments: features.drafts.attachments,
              publishing: publishing, mentionSource: features.reading.reader,
              typeaheadSource: features.reading.typeahead,
              gifSource: features.reading.gifs,
              communitySource: features.publishing.community,
              communityReader: features.reading.reader,
              threadMediaPolicy: features.availability.threadMediaPolicy,
              uploads: features.availability.uploads))
          if case .reply = target { presentation.choosingReply = true }
          router.composing = presentation
        },
        composeVideo: { source, context in
          let publishing = features.availability.canPublish ? features.publishing.coordinator : nil
          router.composing = ComposerPresentation(
            model: ComposerModel(
              owner: account,
              draft: Draft(
                owner: account.id, target: .newPost, text: "", videoSource: source),
              context: context, drafts: features.drafts.store,
              attachments: features.drafts.attachments,
              publishing: publishing, mentionSource: features.reading.reader,
              typeaheadSource: features.reading.typeahead,
              gifSource: features.reading.gifs,
              communitySource: features.publishing.community,
              communityReader: features.reading.reader,
              threadMediaPolicy: features.availability.threadMediaPolicy,
              uploads: features.availability.uploads))
        },
        exportPost: { post, translation in
          guard post.owner == account,
            Self.isUncovered(
              router: router, actionConfirmation: actionConfirmation,
              challenges: features.reading.challenges, browser: browser, account: account)
          else { return }
          router.exportingPost = PostImageExportRequest(
            snapshot: PostImageSnapshot(
              post,
              settings: features.settings.sensitiveMedia.settings(for: account),
              translation: translation))
        },
        mediaSaved: { presentation in
          guard presentation.owner == account, navigation.account == account else { return }
          notices.resultNotice = nil
          notices.failedDeletion = nil
          notices.mediaSave = ShellMediaSaveNotice(
            presentation: presentation, owner: account, tab: navigation.selectedTab)
        },
        manage: { request in
          guard request.target.owner == account, navigation.account == account else { return }
          router.replyPermissionsTarget = request
        },
        hiddenReplies: { target in
          guard target.owner == account, navigation.account == account else { return }
          router.hiddenReplyTarget = target
        },
        report: { target in
          guard target.owner == account, navigation.account == account else { return }
          router.reportingPost = target
        },
        browse: { url in
          guard navigation.account == account, scenePhase == .active else { return }
          let preferences = features.settings.preferences
          browser.open(
            preferences.outgoingLink(url), owner: account, inApp: preferences.inAppBrowser)
        },
        listMembership: { user in
          guard navigation.account == account, user.id.userID != account.id.userID else {
            return
          }
          router.listMembershipUser = ListMembershipRequest(owner: account, user: user)
        },
        delete: { post in
          await Self.deletePost(
            post, account: account, navigation: navigation, deletion: features.actions.deletion,
            service: service, notices: notices)
        })
    }
    func readingServices<Content: View>(_ content: Content) -> some View {
      let servicesScope = ReadingServicesScope(
        preferences: features.settings.preferences,
        translationSettings: features.reading.translationSettings,
        chatModel: features.reading.chat,
        audioSpaceCoordinator: features.reading.audioSpaces,
        postTranslator: features.reading.translator,
        mediaLayout: features.reading.mediaLayout,
        postDetailPreheat: features.reading.postDetailPreheat,
        articlePositions: features.reading.articlePositions,
        communityPostUpdates: features.reading.communityUpdates,
        inlinePlaybackPool: inlinePlayback,
        sensitiveMediaSettings: features.settings.sensitiveMedia,
        mediaSaver: features.mediaSaving.saver,
        mediaOperations: features.mediaSaving.operations,
        mediaAccessValidator: features.mediaSaving.validator,
        trendFeedback: features.reading.explore?.feedback,
        readingKeyboard: keyboard,
        readingChromeCoordinator: chrome,
        notificationAttention: notificationAttention,
        actionConfirmation: actionConfirmation,
        composeCapabilities: features.reading.composeCapabilities,
        gifImages: features.reading.gifImages)
      let interactionDirectories = Set(
        (features.availability.canReadPostQuotes ? [PostInteractionDirectory.quotes] : [])
          + (features.availability.canReadPostReposts ? [.reposts] : [])
          + (features.availability.canReadOwnPostLikes ? [.likes] : []))
      let actionHandlers = makeActionHandlers()
      let postActionsScope = ReadingPostActionsScope(
        interactions: features.actions.interactions,
        pollVoting: features.actions.pollVoting,
        deletion: features.actions.deletion,
        deletePost: deleteAction,
        native: features.actions.native,
        timelineFeedback: features.actions.feedback,
        managementUpdates: features.actions.updates,
        editHistoryAvailable: features.availability.canReadEditHistory,
        interactionDirectories: interactionDirectories,
        compose: actions.composeOpener,
        exportPostImage: actions.exportOpener,
        mediaSaveFeedback: actions.mediaSaveFeedback,
        managementPresentation: features.actions.replyPermissions.available
          || features.actions.contentDisclosures.available
          || features.actions.profilePostPins.available
          ? actions.managementPresentation(
            pins: features.actions.profilePostPins.available,
            replies: features.actions.replyPermissions.available,
            disclosures: features.actions.contentDisclosures.available) : nil,
        hiddenReplyPresentation: features.actions.hiddenReplies.available
          ? actions.hiddenReplyPresentation : nil,
        reportPresentation: features.actions.reportPosts == nil
          ? nil : actions.reportPresentation,
        browserOpener: actions.browserOpener,
        actionsOwner: actions)
      let socialScope = ReadingSocialScope(
        follows: features.actions.follows,
        userActions: features.actions.userActions,
        profileRelations: features.actions.profileRelations,
        profileFollowingContexts: features.actions.profileFollowingContexts,
        profileDetails: features.actions.profileDetails,
        profileEditor: features.actions.profileEditor,
        listFollows: features.collections.listFollows,
        listAppearance: features.collections.listAppearance,
        listManagement: features.collections.listManagement,
        listMembershipPresentation: features.collections.listManagement.available
          ? actions.listMembershipPresentation : nil,
        pinning: features.collections.pinning,
        memberships: features.collections.memberships,
        actionsOwner: actions)
      let accountScope = ReadingAccountScope(
        sessionRecovery: sessionRecovery, composerAccount: composerIdentity)
      return
        content
        .environment(\.timelineOverlayPresented, !readingUncovered)
        .modifier(NetworkPathEnvironmentModifier(network: features.reading.network))
        .onAppear { attachPlaybackObservation() }
        .modifier(PostWindowLauncher(service: service))
        .modifier(
          ActionConfirmationPresenter(
            confirmation: actionConfirmation, owner: account,
            accountLabel: composerIdentity.username.map { "@" + $0 } ?? composerIdentity.name)
        )
        .environment(
          \.timelineFilters,
          features.settings.filters.filters.account == account.id
            ? features.settings.filters.filters : pendingFilters
        )
        .sheet(item: $router.mediaSaveDetails) { presentation in
          MediaSaveResultsView(
            presentation: presentation, saver: features.mediaSaving.saver,
            images: features.reading.images, environment: features.reading.network.environment)
        }
        .environment(\.readingServices, servicesScope)
        .environment(\.readingAccount, accountScope)
        .environment(\.postActions, postActionsScope)
        .environment(\.socialActions, socialScope)
        .environment(
          \.openURL,
          OpenURLAction { [navigation, account, scenePhase, features, openURL, browser] url in
            guard navigation.account == account, scenePhase == .active else { return .discarded }
            let destination = features.settings.preferences.outgoingLink(url)
            let resolution = LinkResolver.resolve(destination)
            if let fallback = UnavailableRouteFallback.webURL(
              for: resolution, originalURL: destination,
              canUseChat: features.availability.canUseChat,
              canListenSpaces: features.availability.canListenSpaces
                && features.reading.audioSpaces.isAvailable)
            {
              if fallback == url { return .systemAction }
              openURL(fallback)
              return .handled
            }
            switch resolution {
            case .externalWeb:
              guard features.settings.preferences.inAppBrowser else {
                return destination == url ? .systemAction : .systemAction(destination)
              }
              browser.open(destination, owner: account, inApp: true)
            case .unsupported: return .discarded
            default: navigation.open(resolution, inPlace: true)
            }
            return .handled
          }
        )
        .modifier(ShellActionsAnchor(actions: actions, handlers: actionHandlers))
    }

    func postPresentations<Content: View>(_ content: Content) -> some View {
      content
        .sheet(item: $router.hiddenReplyTarget) { target in
          if target.owner == account, navigation.account == account {
            HiddenReplyView(target: target, model: features.actions.hiddenReplies)
          }
        }
        .sheet(item: $router.replyPermissionsTarget) { request in
          if request.target.owner == account, navigation.account == account {
            ReplyPermissionsView(
              target: request.target, model: features.actions.replyPermissions,
              disclosures: features.actions.contentDisclosures,
              pins: features.actions.profilePostPins, allowsReplyPermissions: request.isRoot)
          }
        }
        .sheet(item: $router.reportingPost) { target in
          if target.owner == account, navigation.account == account,
            let preparation = features.actions.reportPosts
          {
            PostReportSheet(target: target, service: service, preparation: preparation)
          }
        }
        .sheet(item: $router.listMembershipUser) { request in
          if request.owner == account, navigation.account == account {
            ListMembershipSheet(
              user: request.user, owner: account, reading: features.reading,
              collections: features.collections
            )
            .presentationDetents([.medium, .large])
          }
        }
        .sheet(item: $router.exportingPost) { request in
          PostImageExportView(
            snapshot: request.snapshot, images: features.reading.images,
            environment: features.reading.network.environment, saver: features.mediaSaving.saver)
        }
    }

    func composerPresentations<Content: View>(_ content: Content) -> some View {
      content
        .sheet(
          item: Binding(
            get: { router.browsingDrafts == nil ? router.composing : nil },
            set: { router.composing = $0 }),
          onDismiss: dismissedComposer
        ) { presentation in
          composerEditor(presentation)
            .modifier(
              ComposeButtonZoom(tab: presentation.composeButton, namespace: composeNamespace))
        }
        .sheet(
          item: Binding(
            get: { router.browsingDrafts == nil ? router.composingThread : nil },
            set: { router.composingThread = $0 })
        ) { presentation in
          threadEditor(presentation)
        }
        .sheet(isPresented: $router.managingTimelines, onDismiss: openChosenCustomSource) {
          ManageTimelinesView(
            owner: account, service: service, reading: features.reading,
            collections: features.collections, pinnedPage: pinned,
            openCustomSource: { source in
              router.openingCustomSource = source
              router.managingTimelines = false
            }
          )
          .id(account)
        }
        .sheet(
          item: $router.browsingDrafts,
          onDismiss: dismissedDrafts
        ) { list in
          DraftsView(
            list: list, attachments: features.drafts.attachments, notices: notices,
            editorPresented: router.composing != nil || router.composingThread != nil,
            open: {
              router.composing = ComposerPresentation(model: makeComposer($0, owner: account))
            },
            openThread: { openThread($0) },
            newPost: {
              router.composing = ComposerPresentation(
                model: makeComposer(
                  Draft(owner: account.id, target: .newPost, text: ""), owner: account))
            },
            openPost: { openPostedPost($0, tab: navigation.selectedTab) }
          )
          // The scene's notice host, without write failures (those stay with their pages), so
          // the notices here come and go and replace one another as they do over the tabs.
          .modifier(
            SceneNoticeHost(
              reader: features.reading.reader, actions: features.actions,
              collections: features.collections, account: account, service: service,
              includeWriteFailures: false, notices: notices
            ) { _ in
              publicationNotice(navigation.selectedTab, fallback: nil)
            }
          )
          .sheet(item: $router.composing, onDismiss: dismissedComposer) { composerEditor($0) }
          .sheet(item: $router.composingThread, onDismiss: { Task { await list.load() } }) {
            threadEditor($0)
          }
        }
    }

    func composerEditor(_ presentation: ComposerPresentation) -> some View {
      @Bindable var presentation = presentation
      return Group {
        if presentation.choosingReply {
          ReplyDraftChoice(model: presentation.model) { draft in
            guard router.composing === presentation, navigation.account == account,
              presentation.model.owner == account
            else { return }
            if let draft {
              presentation.model = makeComposer(
                draft, owner: account, context: presentation.model.context)
            }
            presentation.choosingReply = false
          }
        } else if let post = presentation.remote,
          let unsent = features.publishing.unsentModel(owner: account),
          unsent.owner == presentation.model.owner
        {
          UnsentEditorView(model: unsent, post: post, local: nil, kind: .draft)
        } else {
          ComposerView(
            model: presentation.model,
            zoomsFromButton: ComposeButtonZoom.zooms(
              from: presentation.composeButton, reduceMotion: reduceMotion),
            images: features.reading.images,
            gifImages: features.reading.gifImages,
            unsent: features.publishing.unsentModel(owner: account),
            mediaEnvironment: features.reading.network.environment,
            onDraftSelected: { choice in
              guard router.composing === presentation, presentation.model.owner == account,
                navigation.account == account, presentation.model.canLeaveForDraftSwitch
              else { return }
              switch choice {
              case .local(let draft):
                guard draft.owner == account.id else { return }
                presentation.model = makeComposer(draft, owner: account)
              case .remote(let post): presentation.remote = post
              }
            },
            onReviewProfile: {
              guard router.composing === presentation, presentation.model.owner == account,
                navigation.account == account, !presentation.model.edited,
                presentation.model.canReviewPublication
              else { return }
              if presentation.model.isReplyTarget {
                presentation.reviewingReply = true
                return
              }
              router.publicationReview = (account, navigation.selectedTab)
              router.composing = nil
            },
            onDraftSaved: { noteSavedDraft() },
            onContinueAsThread: {
              guard router.composing === presentation,
                router.continuingThread == nil,
                router.composingThread == nil,
                presentation.model.owner == account,
                navigation.account == account,
                let thread = presentation.model.continueAsThread()
              else { return }
              router.continuingThread = thread
              router.composing = nil
            }
          ) { target, post in
            guard presentation.model.owner == account, navigation.account == account else {
              return
            }
            features.actions.updates.published(post, target: target, owner: account)
            let shown = navigation.stack(navigation.selectedTab).path.last
            notices.resultNotice = PostResultNotice(
              owner: account, tab: navigation.selectedTab, target: target, post: post, shown: shown)
            let barrier = ContinuousClock.now
            router.ownProfileReadAfter = barrier
            ownProfile.reload(notBefore: barrier)
            guard let community = target.communityDestination,
              presentation.model.owner == account, navigation.account == account
            else { return }
            router.postedCommunity = (community.id, account)
          }.id(presentation.model.draft.id)
            .sheet(isPresented: $presentation.reviewingReply) {
              if case .reply(let parent) = presentation.model.target,
                presentation.model.owner == account
              {
                ReplyReviewPage(parent: parent, account: account, reading: features.reading)
              }
            }
        }
      }
    }

    func threadEditor(_ presentation: ThreadComposerPresentation) -> some View {
      ThreadComposerView(
        model: presentation.model,
        onConfirmed: { post in
          guard presentation.model.owner == account, navigation.account == account else { return }
          features.actions.updates.published(post, target: .newPost, owner: account)
          notices.resultNotice = PostResultNotice(
            owner: account, tab: navigation.selectedTab, kind: .thread, post: post)
          let barrier = ContinuousClock.now
          router.ownProfileReadAfter = barrier
          ownProfile.reload(notBefore: barrier)
        },
        onDraftSaved: { noteSavedDraft() }
      )
    }

    func accountPresentations<Content: View>(_ content: Content) -> some View {
      content
        .alert(
          "Update available",
          isPresented: Binding(
            get: { features.settings.updates.launchAlertRelease != nil },
            set: { if !$0 { features.settings.updates.launchAlertRelease = nil } }),
          presenting: features.settings.updates.launchAlertRelease
        ) { release in
          Button("View on GitHub") { openURL(release.releaseURL) }
          Button("Later", role: .cancel) {}
        } message: { release in
          Text("Roost \(release.version.displayTag) is available on GitHub.")
        }
        .alert(
          "Some shared items were not added",
          isPresented: Binding(
            get: { router.shareNotice != nil }, set: { if !$0 { router.shareNotice = nil } }),
          presenting: router.shareNotice
        ) { _ in
          Button("OK", role: .cancel) {}
        } message: { report in
          if report.discarded > 0 {
            Text("Shared items that could not be read were removed: \(report.discarded).")
          } else {
            Text("Shared items not added yet: \(report.kept). They are kept for a later try.")
          }
        }
        .alert(
          "Account change failed",
          isPresented: Binding(
            get: { router.accountSwitchFailure != nil },
            set: { if !$0 { router.accountSwitchFailure = nil } })
        ) {
          Button("OK", role: .cancel) {}
        } message: {
          Text(router.accountSwitchFailure ?? String(localized: "Please try again."))
        }
        .onChange(of: router.managingAccounts) {
          if managingAccounts != router.managingAccounts {
            managingAccounts = router.managingAccounts
          }
        }
        .onChange(of: managingAccounts, initial: true) {
          if router.managingAccounts != managingAccounts {
            router.managingAccounts = managingAccounts
          }
        }
        .sheet(
          item: Binding(
            get: { challenge },
            set: { if $0 == nil, let challenge { features.reading.challenges.cancel(challenge) } })
        ) { presentation in
          ChallengeSheet(
            presentation: presentation, center: features.reading.challenges, service: service)
        }
        .accessibilityIdentifier("reading-tabs")
    }

    func showDrafts() {
      if notices.resultNotice?.kind == .draftSaved { notices.resultNotice = nil }
      router.browsingDrafts = DraftListModel(
        owner: account, store: features.drafts.store, publishing: publishing,
        threadPublishing: features.publishing.threads, threadStore: features.drafts.threads,
        unsent: features.publishing.unsentModel(owner: account))
    }
    /// The editor is gone once this shows, so the save is confirmed where the person is.
    func noteSavedDraft() {
      guard navigation.account == account else { return }
      notices.resultNotice = PostResultNotice(
        owner: account, tab: navigation.selectedTab, kind: .draftSaved)
    }
    func dismissedComposer() {
      if let group = router.continuingThread {
        router.continuingThread = nil
        if group.owner == account.id, navigation.account == account, router.composingThread == nil {
          openThread(group)
        } else {
          let files = group.items.flatMap(\.allAttachments)
          let store = features.drafts.attachments
          Task { await ComposerAttachmentIO.removeFiles(files, owner: group.owner, from: store) }
        }
        return
      }
      if let list = router.browsingDrafts { Task { await list.load() } }
      if let review = router.publicationReview {
        router.publicationReview = nil
        guard review.owner == account, navigation.account == account,
          navigation.selectedTab == review.tab, scenePhase == .active, accountVisible
        else { return }
        router.browsingDrafts = nil
        let route = AppRoute.user(.id(UserIdentity(userID: account.id.userID)))
        let path = navigation.stack(review.tab)
        if path.path.last != route { path.path.append(route) }
        // The confirmed post already started a fresh read; reuse it rather than restart it.
        ownProfile.reload(notBefore: router.ownProfileReadAfter)
        return
      }
      if router.browsingDrafts != nil {
        router.postedCommunity = nil
        return
      }
      guard let destination = router.postedCommunity else { return }
      router.postedCommunity = nil
      guard destination.owner == account, navigation.account == account else { return }
      navigation.showPostedCommunity(destination.id, owner: account)
      if let notice = notices.resultNotice, notice.owner == account,
        notice.tab == navigation.selectedTab
      {
        notices.resultNotice = notice.reissued()
      }
    }

    /// The source chosen in Timelines opens after the sheet has slid away, so the page being
    /// pushed is not hidden under it.
    func openChosenCustomSource() {
      guard let source = router.openingCustomSource else { return }
      router.openingCustomSource = nil
      guard navigation.account == account else { return }
      if source.pinnedToHome {
        navigation.open(.tab(.home))
        navigation.showPinned(source.homePinID)
      } else {
        navigation.open(.route(.customTimeline(source.id)))
      }
    }

    func dismissedDrafts() {
      if let opening = router.openingFromDrafts {
        router.openingFromDrafts = nil
        if navigation.account == account, navigation.selectedTab == opening.tab {
          navigation.stack(opening.tab).path.append(opening.route)
        }
      }
      if let notice = router.waitingShareNotice {
        router.waitingShareNotice = nil
        router.shareNotice = notice
      }
    }

    func makeComposer(_ draft: Draft, owner: AccountRef, context: ComposeContext? = nil)
      -> ComposerModel
    {
      ComposerModel(
        owner: owner, draft: draft, context: context, drafts: features.drafts.store,
        attachments: features.drafts.attachments, publishing: publishing,
        mentionSource: features.reading.reader, typeaheadSource: features.reading.typeahead,
        gifSource: features.reading.gifs, communitySource: features.publishing.community,
        communityReader: features.reading.reader,
        threadMediaPolicy: features.availability.threadMediaPolicy,
        uploads: features.availability.uploads)
    }
  }

  /// A post editor opened from a tab's New post button grows out of that button and shrinks
  /// back into it, as the system's apps do; opened any other way (a reply, a draft, a
  /// shortcut), or under Reduce Motion, it is the ordinary sheet.
  struct ComposeButtonZoom: ViewModifier {
    let tab: AppTab?
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Held from the first frame, so turning Reduce Motion on while the editor is open does
    /// not rebuild it.
    @State private var zooms: Bool?
    static func id(_ tab: AppTab) -> String { "compose-" + tab.rawValue }
    static func zooms(from tab: AppTab?, reduceMotion: Bool) -> Bool {
      tab != nil && !reduceMotion
    }
    @ViewBuilder func body(content: Content) -> some View {
      let zoom = zooms ?? Self.zooms(from: tab, reduceMotion: reduceMotion)
      Group {
        if zoom, let tab {
          content.navigationTransition(.zoom(sourceID: Self.id(tab), in: namespace))
        } else {
          content
        }
      }
      .onAppear { if zooms == nil { zooms = zoom } }
    }
  }

  private struct PostResultNoticeLifecycle: ViewModifier {
    private struct TimerKey: Equatable {
      let id: UUID?
      let isForeground: Bool
      let voiceOverRunning: Bool
      let draftsVisible: Bool
    }

    let notices: NoticeHost
    let navigation: SceneNavigation
    let draftsPresented: Bool
    @Environment(\.scenePhase) private var scenePhase
    // The iOS 27 SDK declares the `UIAccessibility` namespace unsafe; these reads copy a Bool.
    @State private var voiceOverRunning = unsafe UIAccessibility.isVoiceOverRunning
    @State private var origin: (id: UUID, location: PostResultNoticeLocation)?

    private var currentLocation: PostResultNoticeLocation {
      PostResultNoticeLocation(
        tab: navigation.selectedTab, path: navigation.stack(navigation.selectedTab).path)
    }
    private var draftsVisible: Bool {
      draftsPresented
        || (navigation.selectedTab == .drafts && navigation.stack(.drafts).path.isEmpty)
    }
    private var timerKey: TimerKey {
      TimerKey(
        id: notices.resultNotice?.id, isForeground: scenePhase == .active,
        voiceOverRunning: voiceOverRunning, draftsVisible: draftsVisible)
    }

    func body(content: Content) -> some View {
      content
        .onReceive(
          NotificationCenter.default.publisher(
            for: unsafe UIAccessibility.voiceOverStatusDidChangeNotification)
        ) { _ in
          voiceOverRunning = unsafe UIAccessibility.isVoiceOverRunning
        }
        .onChange(of: scenePhase) {
          if scenePhase == .active {
            voiceOverRunning = unsafe UIAccessibility.isVoiceOverRunning
          }
        }
        .onChange(of: notices.resultNotice?.id, initial: true) {
          origin = notices.resultNotice.map { ($0.id, currentLocation) }
        }
        .onChange(of: currentLocation) {
          guard let notice = notices.resultNotice, let origin, origin.id == notice.id,
            notice.shouldDismissOnNavigation(from: origin.location, to: currentLocation)
          else { return }
          notices.resultNotice = nil
        }
        .task(id: timerKey) {
          // Publication notices with a post link stay for 10 s; other auto-dismissing notices
          // (deleted, X draft, scheduled, or a saved draft while Drafts is open) stay for 5 s.
          // VoiceOver disables auto-dismiss, and background time is excluded (the full delay
          // restarts when the scene returns to the foreground).
          guard scenePhase == .active, let notice = notices.resultNotice,
            let delay = notice.autoDismissDelay(
              draftsVisible: draftsVisible, voiceOverRunning: voiceOverRunning)
          else { return }
          try? await Task.sleep(for: delay)
          guard !Task.isCancelled, notices.resultNotice?.id == notice.id else { return }
          notices.resultNotice = nil
        }
    }
  }
#endif
