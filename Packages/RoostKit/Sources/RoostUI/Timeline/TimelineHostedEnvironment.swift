#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI

  /// Explicit per-key environment bundle injected into `UIHostingConfiguration` cells.
  ///
  /// Intentionally omits trait-derived SwiftUI environment values (`colorScheme`, `dynamicTypeSize`,
  /// `layoutDirection`, `displayScale`, `locale`, `horizontalSizeClass`, `verticalSizeClass`,
  /// `accessibilityReduceMotion`) so UIKit cell traits and per-cell `traitOverrides` stay intact.
  @MainActor
  struct TimelineHostedEnvironment {
    var readingDisplay: ReadingDisplayScope
    var readingServices: ReadingServicesScope
    let translationAhead: AutomaticTranslationSettings?
    var postActions: ReadingPostActionsScope
    var socialActions: ReadingSocialScope
    var postContext: PostContextScope
    var readingAccount: ReadingAccountScope
    var readingDiagnostics: ReadingDiagnosticsScope
    var openRoute: RouteOpener?
    var openURL: OpenURLAction
    var mediaPlaybackResumeScope: MediaPlaybackResumeScope?
    var timelinePageVisible: Bool
    var timelineOverlayPresented: Bool
    var inlinePlaybackEnabled: Bool
    var articleNavigation: ArticleNavigation?
    var networkPath: NetworkPathState
    var timelineFilters: TimelineFilters
    var readingKeyboardTab: AppTab?
    var readingKeyboardDepth: Int
    var readingKeyboardSelection: ReadingKeyboardSelection?
    var readingTopRequest: ReadingTopRequest?
    var scenePhase: ScenePhase
    var tint: Color
    var replyOrderToken: String

    init(
      from env: EnvironmentValues,
      rowState: TimelineRowStateStore,
      playbackResumeScope: MediaPlaybackResumeScope? = nil,
      articleNavigation: ArticleNavigation? = nil,
      pageVisible: Bool,
      inlinePlaybackEnabled: Bool,
      managedConversationRoot: PostIdentity?,
      pollPostRefresh: PollPostRefreshAction? = nil,
      replyOrderToken: String,
      dismissPage: @escaping @MainActor () -> Void
    ) {
      var display = env.readingDisplay
      // The bars over the page size the list, not its rows: a bar coming or going must not
      // reconfigure every visible cell.
      display.pageBars = PageBarInsets()
      self.readingDisplay = display
      self.readingServices = env.readingServices
      translationAhead = AutomaticTranslationSettings(
        env.readingServices.preferences, env.readingServices.translationSettings)
      self.postActions = env.postActions
      self.socialActions = env.socialActions
      var context = env.postContext
      context.rowState = rowState
      context.managedConversationRoot = managedConversationRoot
      context.pollPostRefresh = pollPostRefresh
      context.dismissPage = dismissPage
      self.postContext = context
      self.readingAccount = env.readingAccount
      self.readingDiagnostics = env.readingDiagnostics
      self.openRoute = env.openRoute
      self.openURL = env.openURL
      self.mediaPlaybackResumeScope = playbackResumeScope
      self.timelinePageVisible = pageVisible
      self.timelineOverlayPresented = env.timelineOverlayPresented
      self.inlinePlaybackEnabled = inlinePlaybackEnabled
      self.articleNavigation = articleNavigation
      self.networkPath = env.networkPath
      self.timelineFilters = env.timelineFilters
      self.readingKeyboardTab = env.readingKeyboardTab
      self.readingKeyboardDepth = env.readingKeyboardDepth
      self.readingKeyboardSelection = env.readingKeyboardSelection
      self.readingTopRequest = env.readingTopRequest
      self.scenePhase = env.scenePhase
      self.tint = env.readingDisplay.accent
      self.replyOrderToken = replyOrderToken
    }

    func withCellContext(
      containerWidth: CGFloat,
      visibility: TimelineHostedCellVisibility? = nil,
      inlinePlaybackCoordinator: TimelineInlinePlaybackCoordinator? = nil,
      galleryZoomRegistry: TimelineGalleryZoomRegistry? = nil,
      actionButtonPool: BoundedPostControlPool? = nil,
      itemID: TimelineListItemID? = nil
    ) -> Self {
      var copy = self
      copy.postContext.timelineContainerWidth = containerWidth > 0 ? containerWidth : nil
      copy.postContext.hostedCellVisibility = visibility
      copy.postContext.inlinePlaybackCoordinator = inlinePlaybackCoordinator
      copy.postContext.galleryZoomRegistry = galleryZoomRegistry
      copy.postContext.actionButtonPool = actionButtonPool
      copy.postContext.hostedItemID = itemID
      return copy
    }

    /// Returns `true` when any value that affects row rendering changed.
    /// Avoids reconfiguring visible cells on unrelated SwiftUI updates.
    func renderingDiffers(from other: Self) -> Bool {
      if readingDisplay != other.readingDisplay { return true }
      if readingServices != other.readingServices { return true }
      if postActions != other.postActions { return true }
      if socialActions != other.socialActions { return true }
      if openRoute != other.openRoute { return true }
      if mediaPlaybackResumeScope !== other.mediaPlaybackResumeScope { return true }
      if timelinePageVisible != other.timelinePageVisible { return true }
      if timelineOverlayPresented != other.timelineOverlayPresented { return true }
      if inlinePlaybackEnabled != other.inlinePlaybackEnabled { return true }
      if articleNavigation != other.articleNavigation { return true }
      if networkPath.isSatisfied != other.networkPath.isSatisfied { return true }
      if timelineFilters.revision != other.timelineFilters.revision
        || timelineFilters.settled != other.timelineFilters.settled
      {
        return true
      }
      if readingAccount.followingCount != other.readingAccount.followingCount
        || readingAccount.sessionRecovery != other.readingAccount.sessionRecovery
        || readingAccount.composerAccount?.owner != other.readingAccount.composerAccount?.owner
        || readingAccount.composerAccount?.name != other.readingAccount.composerAccount?.name
        || readingAccount.composerAccount?.username
          != other.readingAccount.composerAccount?.username
      {
        return true
      }
      if postContext.managedConversationRoot != other.postContext.managedConversationRoot {
        return true
      }
      if postContext.rowState !== other.postContext.rowState { return true }
      if postContext.focalPostTranslation?.owner != other.postContext.focalPostTranslation?.owner
        || postContext.focalPostTranslation?.post != other.postContext.focalPostTranslation?.post
        || postContext.focalPostTranslation?.model !== other.postContext.focalPostTranslation?.model
      {
        return true
      }
      if replyOrderToken != other.replyOrderToken { return true }
      if readingKeyboardTab != other.readingKeyboardTab
        || readingKeyboardDepth != other.readingKeyboardDepth
        || readingKeyboardSelection?.id != other.readingKeyboardSelection?.id
        || readingKeyboardSelection?.query != other.readingKeyboardSelection?.query
        || readingKeyboardSelection?.owner != other.readingKeyboardSelection?.owner
      {
        return true
      }
      if scenePhase != other.scenePhase { return true }
      if tint != other.tint { return true }
      return false
    }

    /// Returns `true` when any display input that can change row height changed.
    func layoutHeightDiffers(from other: Self) -> Bool {
      readingDisplay.density != other.readingDisplay.density
        || readingDisplay.lineHeight != other.readingDisplay.lineHeight
        || readingDisplay.typography != other.readingDisplay.typography
        || readingDisplay.mediaSize != other.readingDisplay.mediaSize
    }

    /// Returns `true` when any environment input that changes planned prefetch image requests changed.
    func imagePrefetchDiffers(from other: Self) -> Bool {
      readingDisplay.density != other.readingDisplay.density
        || readingDisplay.imageQuality != other.readingDisplay.imageQuality
        || readingServices.sensitiveMediaSettings !== other.readingServices.sensitiveMediaSettings
        || timelineFilters.revision != other.timelineFilters.revision
        || timelineFilters.settled != other.timelineFilters.settled
    }
  }

  /// Injects every app-owned environment value explicitly without overwriting UIKit cell traits.
  struct TimelineHostedEnvironmentModifier: ViewModifier {
    let values: TimelineHostedEnvironment

    func body(content: Content) -> some View {
      content
        .environment(\.readingDisplay, values.readingDisplay)
        .environment(\.readingServices, values.readingServices)
        .environment(\.postActions, values.postActions)
        .environment(\.socialActions, values.socialActions)
        .environment(\.postContext, values.postContext)
        .environment(\.readingAccount, values.readingAccount)
        .environment(\.readingDiagnostics, values.readingDiagnostics)
        .environment(\.openRoute, values.openRoute)
        .environment(\.openURL, values.openURL)
        .environment(\.mediaPlaybackResumeScope, values.mediaPlaybackResumeScope)
        .environment(\.timelinePageVisible, values.timelinePageVisible)
        .environment(\.timelineOverlayPresented, values.timelineOverlayPresented)
        .environment(\.inlinePlaybackEnabled, values.inlinePlaybackEnabled)
        .environment(\.articleNavigation, values.articleNavigation)
        .environment(\.networkPath, values.networkPath)
        .environment(\.timelineFilters, values.timelineFilters)
        .environment(\.readingKeyboardTab, values.readingKeyboardTab)
        .environment(\.readingKeyboardDepth, values.readingKeyboardDepth)
        .environment(\.readingKeyboardSelection, values.readingKeyboardSelection)
        .environment(\.readingTopRequest, values.readingTopRequest)
        .environment(\.scenePhase, values.scenePhase)
        .tint(values.tint)
    }
  }
#endif
