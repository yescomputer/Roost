import RoostAppleBridges
import RoostApplication
package import RoostDiagnostics
package import RoostDomain
import RoostIdentity
package import RoostMedia
import RoostPlatform
public import SwiftUI

#if DEBUG
  public import Foundation
#endif

/// Scope 1: Stable appearance and typography settings injected at `RoostRootView`.
package struct ReadingDisplayScope: Equatable {
  package var imageQuality: ImageQualityPreference = .auto
  package var density: ReadingDensity = .comfortable
  package var lineHeight: ReadingLineHeight = .standard
  package var typography = ReadingTypography()
  package var accent: Color = .accentColor
  /// Links in what is read and small text actions: the accent, quieter (`QuietLink`).
  package var link: Color = AccentChoice.system.linkColor(on: .system)
  package var pageBackground: Color? = nil
  package var groupedSurface: Color? = nil
  package var mediaSize: MediaSize = .standard
  /// The `pageSegments` and `pageStatusBars` over the page this view is in (`PageBarInsets`).
  package var pageBars = PageBarInsets()

  package init(
    imageQuality: ImageQualityPreference = .auto,
    density: ReadingDensity = .comfortable,
    lineHeight: ReadingLineHeight = .standard,
    typography: ReadingTypography = ReadingTypography(),
    accent: Color = .accentColor,
    link: Color = AccentChoice.system.linkColor(on: .system),
    pageBackground: Color? = nil,
    groupedSurface: Color? = nil,
    mediaSize: MediaSize = .standard
  ) {
    self.imageQuality = imageQuality
    self.density = density
    self.lineHeight = lineHeight
    self.typography = typography
    self.accent = accent
    self.link = link
    self.pageBackground = pageBackground
    self.groupedSurface = groupedSurface
    self.mediaSize = mediaSize
  }
}

/// Scope 2: Account-scoped reading, media, and shell coordination services injected at `ReadingShell`.
/// Its values keep their identity while the account is shown, so the scope compares equal across
/// body passes of the shell and pages that read it are not redrawn for them.
nonisolated struct ReadingServicesScope: Equatable {
  var preferences: PreferencesModel? = nil
  var translationSettings: TranslationSettingsModel? = nil
  var chatModel: ChatModel? = nil
  var audioSpaceCoordinator: AudioStreamCoordinator? = nil
  var postTranslator: (any PostTranslating)? = nil
  var mediaLayout: MediaLayoutModel? = nil
  var postDetailPreheat: PostDetailPreheatCoordinator? = nil
  var articlePositions: ArticleReadingPositionStore? = nil
  var communityPostUpdates: CommunityPostUpdates? = nil
  var inlinePlaybackPool: InlinePlaybackPool? = nil
  var sensitiveMediaSettings: SensitiveMediaSettingsModel? = nil
  var mediaSaver: MediaSaver? = nil
  var mediaOperations: MediaOperations? = nil
  var mediaAccessValidator: MediaAccessValidator? = nil
  var trendFeedback: TrendFeedbackModel? = nil
  var readingKeyboard: ReadingKeyboardCoordinator? = nil
  var readingChromeCoordinator: ReadingChromeCoordinator? = nil
  var notificationAttention: NotificationAttention? = nil
  var actionConfirmation: ActionConfirmation? = nil
  var composeCapabilities: ComposeCapabilitiesModel? = nil
  /// Loads GIPHY pictures without any X credential.
  var gifImages: (any ImageLoading)? = nil

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.preferences === rhs.preferences && lhs.translationSettings === rhs.translationSettings
      && lhs.chatModel === rhs.chatModel
      && lhs.audioSpaceCoordinator === rhs.audioSpaceCoordinator
      && ScopeIdentity.same(lhs.postTranslator, rhs.postTranslator)
      && lhs.mediaLayout === rhs.mediaLayout && lhs.postDetailPreheat === rhs.postDetailPreheat
      && lhs.articlePositions === rhs.articlePositions
      && lhs.communityPostUpdates === rhs.communityPostUpdates
      && lhs.inlinePlaybackPool === rhs.inlinePlaybackPool
      && lhs.sensitiveMediaSettings === rhs.sensitiveMediaSettings
      && ScopeIdentity.same(lhs.mediaSaver, rhs.mediaSaver)
      && lhs.mediaOperations === rhs.mediaOperations
      && ScopeIdentity.same(lhs.mediaAccessValidator, rhs.mediaAccessValidator)
      && lhs.trendFeedback === rhs.trendFeedback && lhs.readingKeyboard === rhs.readingKeyboard
      && lhs.readingChromeCoordinator === rhs.readingChromeCoordinator
      && lhs.notificationAttention === rhs.notificationAttention
      && lhs.actionConfirmation === rhs.actionConfirmation
      && lhs.composeCapabilities === rhs.composeCapabilities
      && ScopeIdentity.same(lhs.gifImages, rhs.gifImages)
  }
}

/// Recovery state and actions for the shown account when its saved session cannot be used.
package struct SessionRecoveryPrompt: Equatable {
  package let title: String
  package let reason: String
  package let isKeychainLocked: Bool
  package let canSignIn: Bool
  package let isBusy: Bool
  package let signInAgain: @MainActor () -> Void
  package let manageAccounts: @MainActor () -> Void
  package let retryUnlock: @MainActor () -> Void

  package init(
    title: String,
    reason: String,
    isKeychainLocked: Bool,
    canSignIn: Bool,
    isBusy: Bool,
    signInAgain: @escaping @MainActor () -> Void,
    manageAccounts: @escaping @MainActor () -> Void,
    retryUnlock: @escaping @MainActor () -> Void
  ) {
    self.title = title
    self.reason = reason
    self.isKeychainLocked = isKeychainLocked
    self.canSignIn = canSignIn
    self.isBusy = isBusy
    self.signInAgain = signInAgain
    self.manageAccounts = manageAccounts
    self.retryUnlock = retryUnlock
  }

  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.title == rhs.title && lhs.reason == rhs.reason
      && lhs.isKeychainLocked == rhs.isKeychainLocked
      && lhs.canSignIn == rhs.canSignIn && lhs.isBusy == rhs.isBusy
  }
}

/// Values about the shown account that change while it is shown, kept apart from the stable
/// scopes so a change here redraws only the views that read it.
struct ReadingAccountScope {
  /// How many accounts the account follows, inside a tab's pages.
  var followingCount: Int? = nil
  var sessionRecovery: SessionRecoveryPrompt? = nil
  #if canImport(UIKit)
    var composerAccount: ComposerAccount? = nil
  #endif
}

/// Identity comparison for the scopes' services. Objects and actors compare by identity. A
/// service that is a value is made once per account, together with the objects beside it in
/// its scope, and changes only with them, so for it the objects' identities decide.
nonisolated enum ScopeIdentity {
  static func same(_ lhs: Any?, _ rhs: Any?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): true
    case (let lhs?, let rhs?):
      if type(of: lhs) is AnyClass, type(of: rhs) is AnyClass {
        (lhs as AnyObject) === (rhs as AnyObject)
      } else {
        type(of: lhs) == type(of: rhs)
      }
    default: false
    }
  }
}

/// Scope 3: Account-scoped post interactions, management, and presentations injected at `ReadingShell`.
/// The shell's openers forward to `actionsOwner`, whose identity stands for theirs.
nonisolated struct ReadingPostActionsScope: Equatable {
  var interactions: PostInteractionsModel? = nil
  var pollVoting: PollVotingModel? = nil
  var deletion: PostDeletionModel? = nil
  var deletePost: DeletePostAction? = nil
  var native: PostActionsModel? = nil
  var timelineFeedback: TimelineFeedbackModel? = nil
  var managementUpdates: PostManagementUpdates? = nil
  var editHistoryAvailable = false
  var interactionDirectories: Set<PostInteractionDirectory> = []
  var compose: ComposeOpener? = nil
  var exportPostImage: PostImageExportAction? = nil
  var mediaSaveFeedback: MediaSaveFeedback? = nil
  var managementPresentation: PostManagementPresentation? = nil
  var hiddenReplyPresentation: HiddenReplyPresentation? = nil
  var reportPresentation: PostReportPresentation? = nil
  var postWindowOpener: PostWindowOpener? = nil
  #if canImport(UIKit)
    var browserOpener: BrowserOpener? = nil
  #endif
  /// Owns the openers above. Without one, the openers cannot be compared and the scope never
  /// equals another.
  var actionsOwner: AnyObject? = nil

  static func == (lhs: Self, rhs: Self) -> Bool {
    if let owner = lhs.actionsOwner {
      guard owner === rhs.actionsOwner else { return false }
    } else {
      guard rhs.actionsOwner == nil else { return false }
      #if canImport(UIKit)
        guard lhs.browserOpener == nil, rhs.browserOpener == nil else { return false }
      #endif
      guard lhs.deletePost == nil, rhs.deletePost == nil,
        lhs.compose == nil, rhs.compose == nil,
        lhs.exportPostImage == nil, rhs.exportPostImage == nil,
        lhs.mediaSaveFeedback == nil, rhs.mediaSaveFeedback == nil,
        lhs.managementPresentation == nil, rhs.managementPresentation == nil,
        lhs.hiddenReplyPresentation == nil, rhs.hiddenReplyPresentation == nil,
        lhs.reportPresentation == nil, rhs.reportPresentation == nil
      else { return false }
    }
    #if canImport(UIKit)
      guard (lhs.browserOpener == nil) == (rhs.browserOpener == nil) else { return false }
    #endif
    return (lhs.deletePost == nil) == (rhs.deletePost == nil)
      && (lhs.compose == nil) == (rhs.compose == nil)
      && (lhs.exportPostImage == nil) == (rhs.exportPostImage == nil)
      && (lhs.mediaSaveFeedback == nil) == (rhs.mediaSaveFeedback == nil)
      && (lhs.hiddenReplyPresentation == nil) == (rhs.hiddenReplyPresentation == nil)
      && (lhs.reportPresentation == nil) == (rhs.reportPresentation == nil)
      && lhs.managementPresentation?.pins == rhs.managementPresentation?.pins
      && lhs.managementPresentation?.replies == rhs.managementPresentation?.replies
      && lhs.managementPresentation?.disclosures == rhs.managementPresentation?.disclosures
      && lhs.postWindowOpener == rhs.postWindowOpener
      && lhs.interactions === rhs.interactions && lhs.pollVoting === rhs.pollVoting
      && lhs.deletion === rhs.deletion && lhs.native === rhs.native
      && lhs.timelineFeedback === rhs.timelineFeedback
      && lhs.managementUpdates === rhs.managementUpdates
      && lhs.editHistoryAvailable == rhs.editHistoryAvailable
      && lhs.interactionDirectories == rhs.interactionDirectories
  }

  var readOnlyHistory: ReadingPostActionsScope {
    var copy = self
    copy.pollVoting = nil
    return copy
  }
}

/// Scope 4: Account-scoped profile, follow, list, and community models injected at `ReadingShell`.
nonisolated struct ReadingSocialScope: Equatable {
  var follows: FollowModel? = nil
  var userActions: UserActionModel? = nil
  var profileRelations: ProfileRelationsModel? = nil
  var profileFollowingContexts: ProfileFollowingContexts? = nil
  var profileDetails: (any ProfileDetailsReading)? = nil
  var profileEditor: (any OwnProfileEditing)? = nil
  var listFollows: ListFollowModel? = nil
  var listAppearance: ListAppearanceModel? = nil
  var listManagement: ListManagementModel? = nil
  var listMembershipPresentation: ListMembershipPresentation? = nil
  var pinning: PinningModel? = nil
  var memberships: CommunityMembershipModel? = nil
  /// Owns `listMembershipPresentation`; see `ReadingPostActionsScope.actionsOwner`.
  var actionsOwner: AnyObject? = nil

  static func == (lhs: Self, rhs: Self) -> Bool {
    if let owner = lhs.actionsOwner {
      guard owner === rhs.actionsOwner else { return false }
    } else {
      guard rhs.actionsOwner == nil,
        lhs.listMembershipPresentation == nil, rhs.listMembershipPresentation == nil
      else { return false }
    }
    return (lhs.listMembershipPresentation == nil) == (rhs.listMembershipPresentation == nil)
      && lhs.follows === rhs.follows && lhs.userActions === rhs.userActions
      && lhs.profileRelations === rhs.profileRelations
      && lhs.profileFollowingContexts === rhs.profileFollowingContexts
      && ScopeIdentity.same(lhs.profileDetails, rhs.profileDetails)
      && ScopeIdentity.same(lhs.profileEditor, rhs.profileEditor)
      && lhs.listFollows === rhs.listFollows && lhs.listAppearance === rhs.listAppearance
      && lhs.listManagement === rhs.listManagement && lhs.pinning === rhs.pinning
      && lhs.memberships === rhs.memberships
  }
}

/// Scope 5: Process-level diagnostics, app-opening handoffs, and DEBUG-only test overrides.
public struct ReadingDiagnosticsScope {
  package var metricArchive: MetricArchive? = nil
  package var diagnosticExporter: DiagnosticBundleExporter? = nil
  public var appOpeningRequests: AppOpeningRequests? = nil
  #if DEBUG
    public var debugProbeSink = DebugProbeSink()
    public var revealsMediaWarningForDebug = false
    public var syntheticListBannerPhoto: Data? = nil
    var shouldAutoRevealMediaWarning: Bool { revealsMediaWarningForDebug }
  #else
    var shouldAutoRevealMediaWarning: Bool { false }
  #endif

  public init() {}
}

/// Subtree-scoped post context shared across rows, focal posts, replies, and polls on one page.
struct PostContextScope {
  var focalPostTranslation: FocalPostTranslation? = nil
  var managedConversationRoot: PostIdentity? = nil
  var replyOrderControl: AnyView? = nil
  var pollPostRefresh: PollPostRefreshAction? = nil
  /// Measured width of the enclosing timeline scroll container; updated only when the container
  /// width changes (rotation, split view, window resize), never during scrolling.
  var timelineContainerWidth: CGFloat? = nil
  /// Page-scoped storage for transient row reading state (expansion, sensitive media reveal,
  /// carousel selection, inline translation, bookmark removal notice).
  var rowState: TimelineRowStateStore? = nil
  /// Controller-driven visibility bridge injected for cells hosted in the collection view;
  /// `nil` in standalone previews outside a timeline container.
  var hostedCellVisibility: TimelineHostedCellVisibility? = nil
  /// Controller-owned inline playback selection coordinator injected for hosted collection cells.
  var inlinePlaybackCoordinator: TimelineInlinePlaybackCoordinator? = nil
  #if canImport(UIKit)
    /// Controller-owned registry of media tile anchor views for dynamic UIKit gallery zoom transitions.
    var galleryZoomRegistry: TimelineGalleryZoomRegistry? = nil
    /// Controller-owned reuse pool for hosted `BoundedPostControl` instances; drained on teardown.
    weak var actionButtonPool: BoundedPostControlPool? = nil
  #endif
  /// Stable item identity of the enclosing hosted collection cell.
  var hostedItemID: TimelineListItemID? = nil
  /// The tab's bottom notice host: a page that keeps a bar over its own bottom edge (a post's
  /// reply bar) claims its height here, so the notice card floats above that bar.
  var bottomBarClearance: BottomBarClearance? = nil
  /// Page dismissal action bridged across the UIHostingConfiguration cell boundary.
  var dismissPage: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
  @Entry package var readingDisplay = ReadingDisplayScope()
  @Entry var readingServices = ReadingServicesScope()
  @Entry var postActions = ReadingPostActionsScope()
  @Entry var socialActions = ReadingSocialScope()
  @Entry public var readingDiagnostics = ReadingDiagnosticsScope()
  @Entry var postContext = PostContextScope()
  @Entry var readingAccount = ReadingAccountScope()
}
