public import RoostAppleBridges
public import RoostApplication
public import RoostDomain
public import RoostIdentity
public import RoostMedia
public import RoostPlatform

/// Dependencies shared by reading pages. Each model retains its own observation and lifetime.
@MainActor public struct ReadingServices {
  public let reader: TimelineReader
  public let images: ImageLoader
  /// GIPHY previews: a separate loader whose authorization sends no X credential and stays on
  /// the reviewed GIPHY media hosts.
  public let gifImages: any ImageLoading
  public let network: NetworkStatus
  public let preferences: PreferencesModel
  public let translationSettings: TranslationSettingsModel?
  public let challenges: ChallengeCenter
  public let seen: any SeenStoring
  public let history: any ReadingHistoryStoring
  public let searchHistory: SearchHistoryModel
  /// X's topic catalog for hidden topics, read once per account session for every page.
  public let snoozeTopics: SnoozeTopicsModel
  public let translator: any PostTranslating
  public let communityUpdates: CommunityPostUpdates
  /// X's own completion and GIF reads. Nil for accounts without reviewed records.
  public let typeahead: (any TypeaheadSearching)?
  public let gifs: (any GifSearching)?
  public let searchLanguages: (any SearchLanguageReading)?
  public let availability: ServiceCapabilities
  public let mediaLayout: MediaLayoutModel
  public let postDetailPreheat: PostDetailPreheatCoordinator
  public let articlePositions: ArticleReadingPositionStore
  public let chat: ChatModel
  public let audioSpaces: AudioStreamCoordinator
  public var explore: ExploreFeatures? = nil
  /// The posting account's limits for its editors; nil without a reviewed way to read them.
  public let composeCapabilities: ComposeCapabilitiesModel?

  package init(
    reader: TimelineReader,
    images: ImageLoader,
    gifImages: any ImageLoading,
    network: NetworkStatus,
    preferences: PreferencesModel,
    translationSettings: TranslationSettingsModel? = nil,
    challenges: ChallengeCenter,
    seen: any SeenStoring,
    history: any ReadingHistoryStoring,
    searchHistory: SearchHistoryModel,
    snoozeTopics: SnoozeTopicsModel,
    translator: any PostTranslating,
    communityUpdates: CommunityPostUpdates,
    typeahead: (any TypeaheadSearching)?,
    gifs: (any GifSearching)?,
    searchLanguages: (any SearchLanguageReading)?,
    availability: ServiceCapabilities,
    mediaLayout: MediaLayoutModel,
    postDetailPreheat: PostDetailPreheatCoordinator,
    articlePositions: ArticleReadingPositionStore = ArticleReadingPositionStore(),
    chat: ChatModel,
    audioSpaces: AudioStreamCoordinator,
    explore: ExploreFeatures? = nil,
    composeCapabilities: ComposeCapabilitiesModel? = nil
  ) {
    self.reader = reader
    self.images = images
    self.gifImages = gifImages
    self.network = network
    self.preferences = preferences
    self.translationSettings = translationSettings
    self.challenges = challenges
    self.seen = seen
    self.history = history
    self.searchHistory = searchHistory
    self.snoozeTopics = snoozeTopics
    self.translator = translator
    self.communityUpdates = communityUpdates
    self.typeahead = typeahead
    self.gifs = gifs
    self.searchLanguages = searchLanguages
    self.availability = availability
    self.mediaLayout = mediaLayout
    self.postDetailPreheat = postDetailPreheat
    self.articlePositions = articlePositions
    self.chat = chat
    self.audioSpaces = audioSpaces
    self.explore = explore
    self.composeCapabilities = composeCapabilities
  }
}

@MainActor public struct SettingsServices {
  public let preferences: PreferencesModel
  public let translation: TranslationSettingsModel?
  public let filters: FilterRulesModel
  public let storage: CacheStorageModel
  public let searchSafety: SearchSafetyModel
  public let notificationFilters: XNotificationFeatures
  public let sensitiveMedia: SensitiveMediaSettingsModel
  public let updates: AppUpdateModel

  package init(
    preferences: PreferencesModel,
    translation: TranslationSettingsModel? = nil,
    filters: FilterRulesModel,
    storage: CacheStorageModel,
    searchSafety: SearchSafetyModel,
    notificationFilters: XNotificationFeatures,
    sensitiveMedia: SensitiveMediaSettingsModel,
    updates: AppUpdateModel
  ) {
    self.preferences = preferences
    self.translation = translation
    self.filters = filters
    self.storage = storage
    self.searchSafety = searchSafety
    self.notificationFilters = notificationFilters
    self.sensitiveMedia = sensitiveMedia
    self.updates = updates
  }
}

@MainActor public struct DraftResources {
  public let store: any DraftStoring
  public let threads: any ThreadDraftStoring
  public let attachments: any AttachmentStoring

  package init(
    store: any DraftStoring, threads: any ThreadDraftStoring, attachments: any AttachmentStoring
  ) {
    self.store = store
    self.threads = threads
    self.attachments = attachments
  }
}

@MainActor public struct CollectionServices {
  public let pinning: PinningModel
  public let listFollows: ListFollowModel
  public let listAppearance: ListAppearanceModel
  public let listManagement: ListManagementModel
  public let memberships: CommunityMembershipModel
  public let customTimelines: CustomTimelinesModel

  public init(
    pinning: PinningModel,
    listFollows: ListFollowModel,
    listAppearance: ListAppearanceModel,
    listManagement: ListManagementModel,
    memberships: CommunityMembershipModel,
    customTimelines: CustomTimelinesModel = CustomTimelinesModel(store: nil, previewer: nil)
  ) {
    self.pinning = pinning
    self.listFollows = listFollows
    self.listAppearance = listAppearance
    self.listManagement = listManagement
    self.memberships = memberships
    self.customTimelines = customTimelines
  }
}

@MainActor public struct PostActionServices {
  public let interactions: PostInteractionsModel
  public let pollVoting: PollVotingModel
  public let deletion: PostDeletionModel
  public let follows: FollowModel
  public let userActions: UserActionModel
  public let replyPermissions: ReplyPermissionsModel
  public let contentDisclosures: PostDisclosureModel
  public let profilePostPins: ProfilePostPinModel
  public let hiddenReplies: HiddenReplyModel
  public let updates: PostManagementUpdates
  public let reportPosts: (any PostReportPreparing)?
  public let profileEditor: (any OwnProfileEditing)?
  public let native: PostActionsModel
  public let feedback: TimelineFeedbackModel
  public let profileRelations: ProfileRelationsModel
  public let profileFollowingContexts: ProfileFollowingContexts
  public let profileDetails: (any ProfileDetailsReading)?

  package init(
    interactions: PostInteractionsModel,
    pollVoting: PollVotingModel,
    deletion: PostDeletionModel,
    follows: FollowModel,
    userActions: UserActionModel,
    replyPermissions: ReplyPermissionsModel,
    contentDisclosures: PostDisclosureModel,
    profilePostPins: ProfilePostPinModel,
    hiddenReplies: HiddenReplyModel,
    updates: PostManagementUpdates,
    reportPosts: (any PostReportPreparing)?,
    profileEditor: (any OwnProfileEditing)?,
    native: PostActionsModel,
    feedback: TimelineFeedbackModel,
    profileRelations: ProfileRelationsModel,
    profileFollowingContexts: ProfileFollowingContexts,
    profileDetails: (any ProfileDetailsReading)?
  ) {
    self.interactions = interactions
    self.pollVoting = pollVoting
    self.deletion = deletion
    self.follows = follows
    self.userActions = userActions
    self.replyPermissions = replyPermissions
    self.contentDisclosures = contentDisclosures
    self.profilePostPins = profilePostPins
    self.hiddenReplies = hiddenReplies
    self.updates = updates
    self.reportPosts = reportPosts
    self.profileEditor = profileEditor
    self.native = native
    self.feedback = feedback
    self.profileRelations = profileRelations
    self.profileFollowingContexts = profileFollowingContexts
    self.profileDetails = profileDetails
  }

  package func invalidate() {
    deletion.invalidate()
    replyPermissions.invalidate()
    contentDisclosures.invalidate()
    profilePostPins.invalidate()
    hiddenReplies.invalidate()
    native.invalidate()
    feedback.invalidate()
    profileRelations.invalidate()
    profileFollowingContexts.invalidate()
  }
}

/// Created on the first composition or publishing action; reading pages do not resolve it.
@MainActor public final class PublishingServices {
  public let coordinator: PublishCoordinator
  public let threads: ThreadPublishCoordinator
  public let community: (any PostCreating)?
  public let unsent: UnsentCoordinator?
  private let drafts: (any DraftStoring)?
  private let unsentJournal: (any UnsentPublicationPersisting)?
  private let quoteAddress: QuoteAddress
  private var unsentModels: [AccountRef: UnsentPostsModel] = [:]
  public func unsentModel(owner: AccountRef) -> UnsentPostsModel? {
    if let existing = unsentModels[owner] { return existing }
    guard let unsent, let drafts, let unsentJournal else { return nil }
    let model = UnsentPostsModel(
      owner: owner, coordinator: unsent, drafts: drafts, journal: unsentJournal,
      publisher: coordinator, quoteAddress: quoteAddress)
    unsentModels[owner] = model
    return model
  }
  package func retainUnsent(_ owners: Set<AccountRef>) {
    for (owner, model) in unsentModels where !owners.contains(owner) {
      model.stop()
      unsentModels[owner] = nil
    }
  }

  package init(
    coordinator: PublishCoordinator, threads: ThreadPublishCoordinator,
    community: (any PostCreating)?, unsent: UnsentCoordinator? = nil,
    drafts: (any DraftStoring)? = nil,
    unsentJournal: (any UnsentPublicationPersisting)? = nil,
    quoteAddress: @escaping QuoteAddress = { _, _ in nil }
  ) {
    self.coordinator = coordinator
    self.threads = threads
    self.community = community
    self.unsent = unsent
    self.drafts = drafts
    self.unsentJournal = unsentJournal
    self.quoteAddress = quoteAddress
  }
}

@MainActor public struct MediaSavingServices {
  private let resolveSaver: @MainActor () -> MediaSaver
  package let operations: MediaOperations
  public let validator: MediaAccessValidator

  /// The saver is resolved on first use so building a scope does no file or adapter work.
  public var saver: MediaSaver { resolveSaver() }

  package init(saver: MediaSaver, operations: MediaOperations, validator: MediaAccessValidator) {
    self.init(resolveSaver: { saver }, operations: operations, validator: validator)
  }

  package init(
    resolveSaver: @escaping @MainActor () -> MediaSaver, operations: MediaOperations,
    validator: MediaAccessValidator
  ) {
    self.resolveSaver = resolveSaver
    self.operations = operations
    self.validator = validator
  }
}

/// Feature surface provided by the composition root (`ReadingEnvironment`) to `ReadingShell`.
@MainActor public protocol ReadingFeaturesProviding: AnyObject {
  var tabCustomizationKey: String { get }
  var availability: ServiceCapabilities { get }
  var reading: ReadingServices { get }
  var settings: SettingsServices { get }
  var actions: PostActionServices { get }
  var collections: CollectionServices { get }
  var drafts: DraftResources { get }
  var mediaSaving: MediaSavingServices { get }
  var cachedPublishing: PublishingServices? { get }
  var publishing: PublishingServices { get }
  func importShares(into account: AccountRef, includeMessages: Bool) async -> ShareImportReport?
  func maintainCaches() async
}

extension ReadingFeaturesProviding {
  package func importShares(into account: AccountRef) async -> ShareImportReport? {
    await importShares(into: account, includeMessages: true)
  }
}
