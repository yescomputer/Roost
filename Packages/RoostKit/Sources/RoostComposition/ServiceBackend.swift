public import Foundation
public import RoostAppleBridges
public import RoostApplication
public import RoostCredentials
public import RoostDomain
public import RoostIdentity
import RoostLive
public import RoostMedia
public import RoostNetworking
public import RoostPersistence
public import RoostPlatform

/// Shared infrastructure passed to a `ServiceBackend` when constructing its feature adapters.
@MainActor public struct ServiceBackendContext {
  public let service: AccountService
  public let persistence: PersistenceActor
  public let root: URL
  public let dataRoot: ApplicationSupportRoot
  public let durableReceipts: DurableAccountReceipts
  public let registerReceiptCleanup: @MainActor (UUID) -> Void
  public let store: TimelineStore
  public let cache: TimelineFileCache
  public let media: MediaDiskCache
  public let challenges: ChallengeCenter
  public let profileEditJournal: ProfileEditJournal
  public let customTimelineSources: CustomTimelineSourceStore
  public let availability: ServiceCapabilities

  let requests: LiveRequestContext
  let plainRequests: LiveRequestContext
  let pollRequests: LiveRequestContext
  let listCreationJournal: ListCreationJournal
  let listDeletionJournal: ListDeletionJournal
  let mutedKeywordJournal: MutedKeywordJournal
  let listBannerJournal: ListBannerJournal
  let uploadWait: ProcessingWaitPolicy
}

/// Core long-lived service adapters initialized with `ReadingAssemblyCore`.
@MainActor public struct CoreBackendAdapters {
  public let chat: (any ChatServing)?
  public let chatCrypto: (any ChatCryptoBridging)?
  public let chatTokens: (any ChatTokenProviding)?
  public let chatPINStore: ChatPINStore?
  public let audioSpaces: (any AudioSpaceServing)?
  public let sensitiveMedia: (any SensitiveMediaSettingsChanging)?
  public let translationKeyStore: (any TranslationAPIKeyStoring)?
  public let cloudTranslationTransport: (any HTTPTransport)?

  public init(
    chat: (any ChatServing)? = nil,
    chatCrypto: (any ChatCryptoBridging)? = nil,
    chatTokens: (any ChatTokenProviding)? = nil,
    chatPINStore: ChatPINStore? = nil,
    audioSpaces: (any AudioSpaceServing)? = nil,
    sensitiveMedia: (any SensitiveMediaSettingsChanging)? = nil,
    translationKeyStore: (any TranslationAPIKeyStoring)? = nil,
    cloudTranslationTransport: (any HTTPTransport)? = nil
  ) {
    self.chat = chat
    self.chatCrypto = chatCrypto
    self.chatTokens = chatTokens
    self.chatPINStore = chatPINStore
    self.audioSpaces = audioSpaces
    self.sensitiveMedia = sensitiveMedia
    self.translationKeyStore = translationKeyStore
    self.cloudTranslationTransport = cloudTranslationTransport
  }
}

/// Timeline data sources bound to `TimelineReader`.
@MainActor public struct TimelineBackendAdapters {
  public let source: any TimelineDataSource
  public let permissionSource: (any TimelineDataSource)?

  public init(
    source: any TimelineDataSource,
    permissionSource: (any TimelineDataSource)? = nil
  ) {
    self.source = source
    self.permissionSource = permissionSource
  }
}

/// Reading-surface service adapters.
@MainActor public struct ReadingBackendAdapters {
  public let snoozeTopics: any SnoozeTopicSource
  public let typeahead: (any TypeaheadSearching)?
  public let gifs: (any GifSearching)?
  public let translator: any PostTranslating
  public let paths: any NetworkPathObserving
  public let imageTransport: any HTTPTransport
  public let gifImages: (any ImageLoading)?
  public let exploreDiscovery: (any ExploreDiscovering)?
  public let exploreSettings: (any ExploreSettingsChanging)?
  public let trendFeedback: (any TrendFeedbackServing)?
  public let searchLanguages: (any SearchLanguageReading)?
  public let composeCapabilities: (any ComposeCapabilitiesReading)?

  public init(
    snoozeTopics: any SnoozeTopicSource,
    typeahead: (any TypeaheadSearching)? = nil,
    gifs: (any GifSearching)? = nil,
    translator: any PostTranslating,
    paths: any NetworkPathObserving,
    imageTransport: any HTTPTransport,
    gifImages: (any ImageLoading)? = nil,
    exploreDiscovery: (any ExploreDiscovering)? = nil,
    exploreSettings: (any ExploreSettingsChanging)? = nil,
    trendFeedback: (any TrendFeedbackServing)? = nil,
    searchLanguages: (any SearchLanguageReading)? = nil,
    composeCapabilities: (any ComposeCapabilitiesReading)? = nil
  ) {
    self.snoozeTopics = snoozeTopics
    self.typeahead = typeahead
    self.gifs = gifs
    self.translator = translator
    self.paths = paths
    self.imageTransport = imageTransport
    self.gifImages = gifImages
    self.exploreDiscovery = exploreDiscovery
    self.exploreSettings = exploreSettings
    self.trendFeedback = trendFeedback
    self.searchLanguages = searchLanguages
    self.composeCapabilities = composeCapabilities
  }
}

/// Post and profile action adapters.
@MainActor public struct ActionBackendAdapters {
  public let following: any FollowPerforming
  public let mutations: any PostMutationPerforming
  public let pollVotes: any PollVotePerforming
  public let deletionFactory: @Sendable () -> any PostDeleting
  public let managementVerifier: any ThreadPostVerifying
  public let profileRelationships: (any ProfileRelationshipChanging)?
  public let profileDetails: (any ProfileDetailsReading)?
  public let profileEditor: (any OwnProfileEditing)?
  public let userActions: any UserActionPerforming
  public let contentDisclosures: (any ContentDisclosureManaging)?
  public let conversationMuting: (any ConversationMuting)?
  public let analytics: (any PostAnalyticsReading)?
  public let timelineFeedback: (any TimelineFeedbackServing)?
  public let reportPosts: (any PostReportPreparing)?
  public let replyPermissions: (any ReplyPermissionManaging)?
  public let profilePostPins: (any ProfilePostPinManaging)?
  public let hiddenReplies: (any HiddenReplyManaging)?

  public init(
    following: any FollowPerforming,
    mutations: any PostMutationPerforming,
    pollVotes: any PollVotePerforming,
    deletionFactory: @escaping @Sendable () -> any PostDeleting,
    managementVerifier: any ThreadPostVerifying,
    profileRelationships: (any ProfileRelationshipChanging)? = nil,
    profileDetails: (any ProfileDetailsReading)? = nil,
    profileEditor: (any OwnProfileEditing)? = nil,
    userActions: any UserActionPerforming,
    contentDisclosures: (any ContentDisclosureManaging)? = nil,
    conversationMuting: (any ConversationMuting)? = nil,
    analytics: (any PostAnalyticsReading)? = nil,
    timelineFeedback: (any TimelineFeedbackServing)? = nil,
    reportPosts: (any PostReportPreparing)? = nil,
    replyPermissions: (any ReplyPermissionManaging)? = nil,
    profilePostPins: (any ProfilePostPinManaging)? = nil,
    hiddenReplies: (any HiddenReplyManaging)? = nil
  ) {
    self.following = following
    self.mutations = mutations
    self.pollVotes = pollVotes
    self.deletionFactory = deletionFactory
    self.managementVerifier = managementVerifier
    self.profileRelationships = profileRelationships
    self.profileDetails = profileDetails
    self.profileEditor = profileEditor
    self.userActions = userActions
    self.contentDisclosures = contentDisclosures
    self.conversationMuting = conversationMuting
    self.analytics = analytics
    self.timelineFeedback = timelineFeedback
    self.reportPosts = reportPosts
    self.replyPermissions = replyPermissions
    self.profilePostPins = profilePostPins
    self.hiddenReplies = hiddenReplies
  }
}

/// Collection, list, and community adapters.
@MainActor public struct CollectionBackendAdapters {
  public let pinning: (any PinnedTimelinesChanging)?
  public let listFollowing: (any ListFollowChanging)?
  public let membership: (any CommunityMembershipChanging)?
  public let lists: (any ListManaging)?
  public let listMuting: (any ListMuting)?
  public let listBanners: (any ListBannerChanging)?
  public let customTimelinePreviewer: (any CustomTimelinePreviewing)?
  public let syntheticSnifferCandidates:
    (@Sendable (WebTimelineSnifferPreset) -> [SniffedTimelineCandidate])?

  public init(
    pinning: (any PinnedTimelinesChanging)? = nil,
    listFollowing: (any ListFollowChanging)? = nil,
    membership: (any CommunityMembershipChanging)? = nil,
    lists: (any ListManaging)? = nil,
    listMuting: (any ListMuting)? = nil,
    listBanners: (any ListBannerChanging)? = nil,
    customTimelinePreviewer: (any CustomTimelinePreviewing)? = nil,
    syntheticSnifferCandidates: (
      @Sendable (WebTimelineSnifferPreset) -> [SniffedTimelineCandidate]
    )? = nil
  ) {
    self.pinning = pinning
    self.listFollowing = listFollowing
    self.membership = membership
    self.lists = lists
    self.listMuting = listMuting
    self.listBanners = listBanners
    self.customTimelinePreviewer = customTimelinePreviewer
    self.syntheticSnifferCandidates = syntheticSnifferCandidates
  }
}

/// Settings and filter adapters.
@MainActor public struct SettingsBackendAdapters {
  public let ruleListTransport: any HTTPTransport
  public let notificationFilters: (any NotificationSettingsChanging)?
  public let mutedKeywords: (any MutedKeywordManaging)?
  public let searchSafety: (any SearchSafetyChanging)?
  public let updateChecker: any AppUpdateChecking

  public init(
    ruleListTransport: any HTTPTransport,
    notificationFilters: (any NotificationSettingsChanging)? = nil,
    mutedKeywords: (any MutedKeywordManaging)? = nil,
    searchSafety: (any SearchSafetyChanging)? = nil,
    updateChecker: any AppUpdateChecking
  ) {
    self.ruleListTransport = ruleListTransport
    self.notificationFilters = notificationFilters
    self.mutedKeywords = mutedKeywords
    self.searchSafety = searchSafety
    self.updateChecker = updateChecker
  }
}

/// Publishing adapters, constructed lazily on first publishing access.
@MainActor public struct PublishingBackendAdapters {
  public let publishing: any PostCreating
  public let threadVerifier: any ThreadPostVerifying
  public let pollCards: PollCardCapabilities?
  public let uploads: any MediaUploadCommands
  public let gifUploads: any MediaUploadCommands
  public let videoUploads: any MediaUploadCommands
  public let choiceImageUploads: any MediaUploadCommands
  public let photoMetadata: any PhotoMetadataWriting
  public let sourceGifs: (any RemoteGifUploading)?
  public let unsent: (any UnsentPostServing)?
  #if DEBUG
    public let unsentJournal: ((UnsentPublicationStore) -> any UnsentPublicationPersisting)?

    public init(
      publishing: any PostCreating,
      threadVerifier: any ThreadPostVerifying,
      pollCards: PollCardCapabilities? = nil,
      uploads: any MediaUploadCommands,
      gifUploads: any MediaUploadCommands,
      videoUploads: any MediaUploadCommands,
      choiceImageUploads: any MediaUploadCommands,
      photoMetadata: any PhotoMetadataWriting,
      sourceGifs: (any RemoteGifUploading)? = nil,
      unsent: (any UnsentPostServing)? = nil,
      unsentJournal: ((UnsentPublicationStore) -> any UnsentPublicationPersisting)? = nil
    ) {
      self.publishing = publishing
      self.threadVerifier = threadVerifier
      self.pollCards = pollCards
      self.uploads = uploads
      self.gifUploads = gifUploads
      self.videoUploads = videoUploads
      self.choiceImageUploads = choiceImageUploads
      self.photoMetadata = photoMetadata
      self.sourceGifs = sourceGifs
      self.unsent = unsent
      self.unsentJournal = unsentJournal
    }
  #else
    public init(
      publishing: any PostCreating,
      threadVerifier: any ThreadPostVerifying,
      pollCards: PollCardCapabilities? = nil,
      uploads: any MediaUploadCommands,
      gifUploads: any MediaUploadCommands,
      videoUploads: any MediaUploadCommands,
      choiceImageUploads: any MediaUploadCommands,
      photoMetadata: any PhotoMetadataWriting,
      sourceGifs: (any RemoteGifUploading)? = nil,
      unsent: (any UnsentPostServing)? = nil
    ) {
      self.publishing = publishing
      self.threadVerifier = threadVerifier
      self.pollCards = pollCards
      self.uploads = uploads
      self.gifUploads = gifUploads
      self.videoUploads = videoUploads
      self.choiceImageUploads = choiceImageUploads
      self.photoMetadata = photoMetadata
      self.sourceGifs = sourceGifs
      self.unsent = unsent
    }
  #endif
}

/// Media saving adapters, constructed lazily on first save access.
@MainActor public struct MediaSavingBackendAdapters {
  public let files: any FileDownloading
  public let photos: any PhotoLibrarySaving

  public init(files: any FileDownloading, photos: any PhotoLibrarySaving) {
    self.files = files
    self.photos = photos
  }
}

/// Complete, pure backend implementation for a single mode (`.live`, `.local`, or `#if DEBUG .synthetic`).
@MainActor public protocol ServiceBackend {
  var mode: BackendMode { get }
  var capabilities: ServiceCapabilities { get }
  var prewarmsLiveSession: Bool { get }

  func makePipeline(transport: any HTTPTransport) throws -> RequestPipeline
  func makeCoreAdapters(context: ServiceBackendContext) -> CoreBackendAdapters
  func makeTimelineAdapters(context: ServiceBackendContext) -> TimelineBackendAdapters
  func makeReadingAdapters(
    context: ServiceBackendContext, reader: TimelineReader
  ) -> ReadingBackendAdapters
  func makeActionAdapters(
    context: ServiceBackendContext, reader: TimelineReader
  ) -> ActionBackendAdapters
  func makeCollectionAdapters(context: ServiceBackendContext) -> CollectionBackendAdapters
  func makeSettingsAdapters(context: ServiceBackendContext) -> SettingsBackendAdapters
  func makePublishingAdapters(
    context: ServiceBackendContext,
    quoteAddress: @escaping @Sendable (PostIdentity, AccountRef) async -> URL?
  ) -> PublishingBackendAdapters
  func makeMediaSavingAdapters(context: ServiceBackendContext) -> MediaSavingBackendAdapters
}

extension ServiceBackend {
  public var prewarmsLiveSession: Bool { false }

  public func makePipeline(transport: any HTTPTransport) throws -> RequestPipeline {
    RequestPipeline(transport: transport, scheduler: try RequestScheduler())
  }
}
