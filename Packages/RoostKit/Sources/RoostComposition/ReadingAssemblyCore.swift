import Foundation
import RoostApplication
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostShare
import RoostUI

struct ReadingAssemblyOptions {
  var attachmentsRoot: URL? = nil
  var dataRoot: ApplicationSupportRoot? = nil
  var shareInbox: ShareInbox? = nil
  var shareItemIDs: Set<UUID>? = nil
  var configuration = ReadingConfiguration.production
  // Internal isolated construction seam: tests never remove the production scratch directory.
  var mediaSaveDirectory: URL? = nil
  var filterStore: (any FilterRuleStoring)? = nil
  var hardLaborSource: (any HardLaborListFetching)? = nil
  /// Shared production ChatPINStore owned by ApplicationModel so AccountService and ReadingEnvironment
  /// never construct duplicate Keychain wrappers or run competing removal passes.
  var sharedChatPINStore: ChatPINStore? = nil
  /// Shared AttachmentStoring owned by ApplicationModel so AccountService removes local attachments
  /// authoritatively during account removal before completeRemoval commits.
  var sharedAttachmentStore: (any AttachmentStoring)? = nil
  /// Shared DurableAccountReceipts barrier owned by ApplicationModel so live journals and
  /// AccountService coordinate removal gating, draining, and deletion across all durable ledgers.
  var sharedDurableReceipts: DurableAccountReceipts? = nil
}

enum ReadingAssemblyEvent { case publishing, mediaSaving }

@MainActor final class ReadingAccountScope {
  let environmentID = UUID()
  var accounts: [AccountID: AccountRef] = [:]
  var revision: UInt64 = 0
  var completedRevision: UInt64? = nil
  var failedSteps: Set<String> = []
  var processedRemovals: [AccountID: UInt64] = [:]
  var processedChatLockEpochs: [AccountID: UInt64] = [:]
  var swept = false
  /// Accounts the last complete maintenance pass ran for; nil until one finishes.
  var maintainedAccounts: [AccountID: AccountRef]? = nil
  var maintenancePasses: UInt64 = 0
  var importingShares = false
  var inFlightSync: Task<Void, Never>? = nil
  var pendingSnapshot: SessionSnapshot? = nil
}

/// Shared stores, request material and namespace; feature models are built by separate factories.
@MainActor final class ReadingAssemblyCore {
  let persistence: PersistenceActor
  let service: AccountService
  let root: URL
  let preferences: PreferencesModel
  let options: ReadingAssemblyOptions
  let backend: any ServiceBackend
  let backendContext: ServiceBackendContext
  let availability: ServiceCapabilities
  let scope = ReadingAccountScope()
  let store: TimelineStore
  let cache: TimelineFileCache
  let media: MediaDiskCache
  let mediaLayouts: MediaLayoutLockStore
  let translationCache: PersistentTranslationCache
  let translationConfigStore: TranslationConfigurationStore
  let translationKeyStore: any TranslationAPIKeyStoring
  let cloudTranslator: CloudPostTranslator
  let seen: SeenStore
  let history: ReadingHistoryStore
  let customTimelineSources: CustomTimelineSourceStore
  let draftStore: DraftStore
  let threadDraftStore: ThreadDraftStore
  let attachmentStore: any AttachmentStoring
  let durableReceipts: DurableAccountReceipts
  private let removerTokens: [UUID]
  var serviceDepartureObserverToken: UUID?
  let drafts: DraftResources
  let shares: SharedDraftImporter?
  let maintenance: CacheMaintenance
  let requestAssembly: ReadingAssemblyRequests
  let challenges: ChallengeCenter
  let pollVoteJournal: PollVoteJournal
  let chatOutboxJournal: ChatOutboxJournal
  let chatPINStore: ChatPINStore
  let usesIndependentChatPINStore: Bool
  let chatCoordinator: ChatCoordinator
  let audioSpaces: AudioStreamCoordinator
  let listCreationJournal: ListCreationJournal
  let mutedKeywordJournal: MutedKeywordJournal
  let listBannerJournal: ListBannerJournal
  let listBannerFiles: ListBannerFileJournal
  var listBannerCleanupFailed = false
  var didRetryListBannerCleanup = false
  var activeListBannerCleanupTask: Task<Void, Never>?
  let listDeletionJournal: ListDeletionJournal
  let profileEditJournal: ProfileEditJournal
  let communityUpdates = CommunityPostUpdates()
  let webClient: WebClientMaterialCache
  let transactions: BrowserMaterialCache<LiveTransactionGenerator>
  let requests: LiveRequestContext
  let plainRequests: LiveRequestContext
  let pollRequests: LiveRequestContext
  let uploadWait: ProcessingWaitPolicy
  let constructed: (ReadingAssemblyEvent) -> Void
  let sensitiveMediaSource: (any SensitiveMediaSettingsChanging)?
  var sensitiveMediaLookup: (@MainActor (AccountRef) -> SensitiveMediaSettings?)?
  var relationshipChanged: (@MainActor (FollowTarget) -> Void)?
  lazy var reader: TimelineReader = makeTimelineReader()
  lazy var mediaAccess: MediaAccessValidator = makeMediaAccess()
  private func makeMediaAccess() -> MediaAccessValidator {
    MediaAccessValidator(
      store: store,
      settings: { [weak self] owner in await self?.sensitiveMediaLookup?(owner) },
      validateOwner: { [service] owner in
        try await service.validateImageAccess(owner)
      },
      readVisibility: { [reader] post, owner in
        try await reader.readVisibility(post: post, owner: owner)
      })
  }

  init(
    persistence: PersistenceActor, service: AccountService, root: URL,
    preferences: PreferencesModel, options: ReadingAssemblyOptions,
    requestAssembly: ReadingAssemblyRequests? = nil,
    constructed: @escaping (ReadingAssemblyEvent) -> Void
  ) throws {
    self.persistence = persistence
    self.service = service
    self.root = root
    self.preferences = preferences
    self.options = options
    self.constructed = constructed
    let backend = options.configuration.backend
    self.backend = backend
    let requestAssembly =
      try requestAssembly
      ?? ReadingAssemblyRequests(service: service, configuration: options.configuration)
    self.requestAssembly = requestAssembly
    challenges = requestAssembly.challenges
    webClient = requestAssembly.webClient
    transactions = requestAssembly.transactions
    requests = requestAssembly.requests
    let store = TimelineStore(
      observations: requests.observations, credentialAuthority: service.credentialAuthority)
    self.store = store
    plainRequests = requestAssembly.plainRequests
    pollRequests = requestAssembly.pollRequests
    let availability = backend.capabilities
    self.availability = availability
    let dataRoot: ApplicationSupportRoot =
      if let explicit = options.dataRoot {
        explicit
      } else if let rawRoot = options.attachmentsRoot {
        try ApplicationSupportRoot.validated(rawRoot)
      } else if let serviceRoot = service.sharedDurableReceipts?.root {
        serviceRoot
      } else {
        try ApplicationSupportRoot.production()
      }
    let draftStore = DraftStore(persistence: persistence)
    let threadStore = ThreadDraftStore(persistence: persistence)
    let attachmentStore: any AttachmentStoring =
      options.sharedAttachmentStore ?? service.sharedAttachments
      ?? AttachmentStore(root: dataRoot.url, gated: true)
    self.draftStore = draftStore
    threadDraftStore = threadStore
    self.attachmentStore = attachmentStore
    drafts = DraftResources(
      store: draftStore,
      threads: threadStore,
      attachments: attachmentStore)
    shares = options.shareInbox.map {
      SharedDraftImporter(
        inbox: $0, drafts: draftStore,
        attachments: attachmentStore, selectedItems: options.shareItemIDs)
    }
    let durableReceipts =
      options.sharedDurableReceipts ?? service.sharedDurableReceipts
      ?? DurableAccountReceipts(root: dataRoot)
    self.durableReceipts = durableReceipts
    let pollVoteJournal = PollVoteJournal(root: dataRoot, fence: durableReceipts)
    self.pollVoteJournal = pollVoteJournal
    let outboxJournal = ChatOutboxJournal(root: dataRoot, fence: durableReceipts)
    chatOutboxJournal = outboxJournal
    let listCreationJournal = ListCreationJournal(root: dataRoot, fence: durableReceipts)
    let listDeletionJournal = ListDeletionJournal(root: dataRoot, fence: durableReceipts)
    let mutedKeywordJournal = MutedKeywordJournal(root: dataRoot, fence: durableReceipts)
    let listBannerJournal = ListBannerJournal(root: dataRoot, fence: durableReceipts)
    self.listCreationJournal = listCreationJournal
    self.listDeletionJournal = listDeletionJournal
    self.mutedKeywordJournal = mutedKeywordJournal
    self.listBannerJournal = listBannerJournal
    let bannerFiles = ListBannerFileJournal(root: dataRoot, fence: durableReceipts)
    listBannerFiles = bannerFiles
    // Pending list-banner file cleanup runs asynchronously after `.ready` via
    // `ReadingEnvironment.retryPendingListBannerCleanupIfNeeded()` so cold start never blocks on
    // disk enumeration or file cleanup.
    // Durable receipts live in Application Support (`dataRoot`), never under `Caches` (`root`).
    let profileEditJournal = ProfileEditJournal(root: dataRoot, fence: durableReceipts)
    self.profileEditJournal = profileEditJournal
    // Perform all throwing store initializations BEFORE registering removers on `durableReceipts`
    // so a throwing init can never leak empty weak remover tokens on a long-lived fence.
    let cache = try TimelineFileCache(
      root: root, policy: options.configuration.cachePolicy,
      credentialAuthority: service.credentialAuthority)
    self.cache = cache
    let media = try MediaDiskCache(persistence: persistence, root: root)
    self.media = media
    let mediaLayouts = MediaLayoutLockStore(
      root: root, credentialAuthority: service.credentialAuthority)
    self.mediaLayouts = mediaLayouts
    let translationCache = PersistentTranslationCache(root: root)
    self.translationCache = translationCache
    let translationConfigStore = TranslationConfigurationStore(root: dataRoot)
    self.translationConfigStore = translationConfigStore
    seen = try SeenStore(persistence: persistence)
    history = ReadingHistoryStore(persistence: persistence)
    let customTimelineSources = CustomTimelineSourceStore(persistence: persistence)
    self.customTimelineSources = customTimelineSources
    maintenance = CacheMaintenance(
      timelines: cache, media: media, seen: seen, mediaLayouts: mediaLayouts,
      translations: translationCache)
    let uploadWait = try ProcessingWaitPolicy()
    self.uploadWait = uploadWait
    // Atomically register additional durable roots, cache root, and fallback receipt fences AFTER
    // all throwing initializers above succeed so a failed init never leaves partial cleanup state.
    try service.registerDurableRoots(
      receiptRoot: dataRoot, cacheRoot: root, fence: durableReceipts)
    var tokens: [UUID] = []
    tokens.append(
      durableReceipts.registerRemover {
        [
          weak pollVoteJournal, weak outboxJournal,
          weak listCreationJournal,
          weak listDeletionJournal, weak listBannerJournal, weak mutedKeywordJournal,
          weak profileEditJournal, weak bannerFiles, weak translationCache,
        ] account in
        try await pollVoteJournal?.removeAccount(account)
        try await outboxJournal?.removeAccount(account)
        try await listCreationJournal?.removeAccount(account)
        try await listDeletionJournal?.removeAccount(account)
        try listBannerJournal?.removeAccount(account)
        try mutedKeywordJournal?.removeAccount(account)
        try await profileEditJournal?.removeAccount(account)
        try bannerFiles?.removeAccount(account)
        await translationCache?.removeAccount(account)
      })
    let backendContext = ServiceBackendContext(
      service: service, persistence: persistence, root: root, dataRoot: dataRoot,
      durableReceipts: durableReceipts, registerReceiptCleanup: { tokens.append($0) },
      store: store, cache: cache, media: media,
      challenges: challenges,
      profileEditJournal: profileEditJournal, customTimelineSources: customTimelineSources,
      availability: availability, requests: requests, plainRequests: plainRequests,
      pollRequests: pollRequests, listCreationJournal: listCreationJournal,
      listDeletionJournal: listDeletionJournal, mutedKeywordJournal: mutedKeywordJournal,
      listBannerJournal: listBannerJournal, uploadWait: uploadWait)
    self.backendContext = backendContext
    let coreAdapters = backend.makeCoreAdapters(context: backendContext)
    let translationKeyStore: any TranslationAPIKeyStoring =
      coreAdapters.translationKeyStore ?? TranslationAPIKeyStore()
    self.translationKeyStore = translationKeyStore
    let cloudTransport: any HTTPTransport =
      coreAdapters.cloudTranslationTransport ?? DeferredHTTPTransport { try URLSessionTransport() }
    cloudTranslator = CloudPostTranslator(transport: cloudTransport, keyStore: translationKeyStore)
    self.removerTokens = tokens
    if let overridePIN = coreAdapters.chatPINStore {
      chatPINStore = overridePIN
      usesIndependentChatPINStore = true
    } else if let shared = options.sharedChatPINStore ?? service.sharedChatPINStore {
      chatPINStore = shared
      usesIndependentChatPINStore = false
    } else {
      chatPINStore = ChatPINStore()
      usesIndependentChatPINStore = true
    }
    chatCoordinator = ChatCoordinator(
      source: coreAdapters.chat,
      crypto: coreAdapters.chatCrypto,
      tokens: coreAdapters.chatTokens,
      outbox: outboxJournal)
    audioSpaces = AudioStreamCoordinator(source: coreAdapters.audioSpaces)
    sensitiveMediaSource = coreAdapters.sensitiveMedia
  }

  deinit {
    for token in removerTokens {
      durableReceipts.unregisterRemover(token)
    }
    let service = self.service
    if let departureToken = serviceDepartureObserverToken {
      Task { @MainActor in service.removeMainAccountDepartureObserver(departureToken) }
    }
  }
}
