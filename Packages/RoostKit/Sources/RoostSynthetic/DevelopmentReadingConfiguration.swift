#if DEBUG
  import RoostAppleBridges
  public import RoostApplication
  import RoostCredentials
  public import Foundation
  public import RoostDomain
  public import RoostIdentity
  import RoostMedia
  import RoostNetworking
  import RoostPersistence
  import RoostProtocol
  public import RoostPlatform
  public import RoostComposition
  import RoostUI

  /// Complete synthetic backend for Debug/test runs. Shared local resources are created once;
  /// publishing and media-saving adapters remain lazy through `ServiceBackend`.
  @MainActor public struct SyntheticServiceBackend: ServiceBackend {
    public let mode: BackendMode = .synthetic
    public let capabilities: ServiceCapabilities = .synthetic
    public let prewarmsLiveSession: Bool = false

    let service: AccountService
    let writes: SyntheticWrites
    let postActions: SyntheticPostActions
    let profile: SyntheticProfileDetails
    let notifications: SyntheticNotificationFilters
    let explore: SyntheticExplore
    let lists: SyntheticListManagement
    let searchLists: SyntheticSearchLists
    let posts: SyntheticThreadPosts
    let network: SyntheticNetworkDrop?
    private let syntheticChat = SyntheticChat()
    private let extraPosts: Int
    private let newPosts: Bool
    private let reposts: Bool
    private let mediaCollection: Bool
    private let systemPhotosVideoFile: URL?
    private let photoDenied: Bool
    private let unsentMode: String
    private let postActionsMode: String
    private let profileMode: String
    private let searchListsMode: String
    private let exploreMode: String
    private let loseCreateAcknowledgement: Bool
    private let scrollBenchProfile: Bool

    func makeTimelineSource(challenges: ChallengeCoordinator) -> SyntheticTimelineDataSource {
      SyntheticTimelineDataSource(
        service: service, challenges: challenges, extraPosts: extraPosts,
        network: network, newPosts: newPosts, reposts: reposts, writes: writes, lists: lists,
        communityPosts: posts, postActionsMode: postActionsMode, profileMode: profileMode,
        searchListsMode: searchListsMode)
    }

    func makeFollowing() -> SyntheticFollowing {
      SyntheticFollowing(writes: writes)
    }

    init(
      service: AccountService, root: URL, attachmentsRoot: URL? = nil,
      extraPosts: Int = 0, networkDrop: Bool = false,
      newPosts: Bool = false, reposts: Bool = false,
      mediaCollection: Bool = false, systemPhotosVideoFile: URL? = nil,
      photoDenied: Bool = false, unsentMode: String = "success",
      postActionsMode: String = "success", profileMode: String = "success",
      searchListsMode: String = "success", notificationFiltersMode: String = "success",
      exploreMode: String = "success", loseCreateAcknowledgement: Bool = false,
      scrollBenchProfile: Bool = false
    ) throws {
      self.service = service
      let writes = SyntheticWrites(
        directory: (attachmentsRoot ?? root).appendingPathComponent(
          "synthetic-writes-v1", isDirectory: true))
      self.writes = writes
      postActions = SyntheticPostActions(service: service, mode: postActionsMode)
      profile = SyntheticProfileDetails(service: service, writes: writes, mode: profileMode)
      notifications = SyntheticNotificationFilters(service: service, mode: notificationFiltersMode)
      explore = SyntheticExplore(service: service, mode: exploreMode)
      let lists = try SyntheticListManagement(
        service: service, root: attachmentsRoot ?? root,
        throttleFirstUpdate: searchListsMode == "local-throttle")
      self.lists = lists
      searchLists = SyntheticSearchLists(service: service, lists: lists, mode: searchListsMode)
      posts = try SyntheticThreadPosts(root: root)
      network = networkDrop ? SyntheticNetworkDrop() : nil
      self.extraPosts = extraPosts
      self.newPosts = newPosts
      self.reposts = reposts
      self.mediaCollection = mediaCollection
      self.systemPhotosVideoFile = systemPhotosVideoFile
      self.photoDenied = photoDenied
      self.unsentMode = unsentMode
      self.postActionsMode = postActionsMode
      self.profileMode = profileMode
      self.searchListsMode = searchListsMode
      self.exploreMode = exploreMode
      self.loseCreateAcknowledgement = loseCreateAcknowledgement
      self.scrollBenchProfile = scrollBenchProfile
    }

    public func makeCoreAdapters(context: ServiceBackendContext) -> CoreBackendAdapters {
      CoreBackendAdapters(
        chat: syntheticChat,
        chatCrypto: syntheticChat,
        chatTokens: syntheticChat,
        chatPINStore: ChatPINStore(store: SyntheticChatSecretStore()),
        audioSpaces: SyntheticAudioSpaces(),
        sensitiveMedia: postActions,
        translationKeyStore: SyntheticTranslationKeyStore(),
        cloudTranslationTransport: SyntheticCloudTranslationTransport())
    }

    public func makeTimelineAdapters(context: ServiceBackendContext) -> TimelineBackendAdapters {
      let source: any TimelineDataSource =
        scrollBenchProfile
        ? SyntheticScrollBenchmarkSource()
        : SyntheticTimelineDataSource(
          service: service, challenges: context.challenges.coordinator, extraPosts: extraPosts,
          network: network, newPosts: newPosts, reposts: reposts, writes: writes, lists: lists,
          communityPosts: posts, postActionsMode: postActionsMode, profileMode: profileMode,
          searchListsMode: searchListsMode)
      return TimelineBackendAdapters(source: source, permissionSource: nil)
    }

    public func makeReadingAdapters(
      context: ServiceBackendContext, reader: TimelineReader
    ) -> ReadingBackendAdapters {
      let imageTransport: any HTTPTransport
      if scrollBenchProfile {
        imageTransport = SyntheticScrollBenchmarkImageTransport()
      } else if mediaCollection {
        imageTransport = SyntheticGalleryImages()
      } else {
        imageTransport = DeferredHTTPTransport { try URLSessionTransport() }
      }
      return ReadingBackendAdapters(
        snoozeTopics: SyntheticSnoozeTopicSource(),
        typeahead: SyntheticTypeahead(),
        gifs: SyntheticGifSearch(),
        translator: SyntheticPostTranslator(),
        paths: network ?? SystemNetworkPaths(),
        imageTransport: imageTransport,
        gifImages: SyntheticGifImages(),
        exploreDiscovery: explore,
        exploreSettings: explore,
        trendFeedback: SyntheticTrendFeedback(store: context.store, mode: exploreMode),
        searchLanguages: searchLists)
    }

    public func makeActionAdapters(
      context: ServiceBackendContext, reader: TimelineReader
    ) -> ActionBackendAdapters {
      let writes = writes
      let profileMode = profileMode
      return ActionBackendAdapters(
        following: SyntheticFollowing(writes: writes),
        mutations: SyntheticPostMutations(writes: writes, mode: postActionsMode),
        pollVotes: SyntheticPollVotes(writes: writes),
        deletionFactory: { SyntheticPostPublisher(writes: writes) },
        managementVerifier: posts,
        profileRelationships: profile,
        profileDetails: profile,
        profileEditor: SyntheticOwnProfileEditor(
          store: context.store, journal: context.profileEditJournal, writes: writes,
          cache: context.cache, imageSelection: profileMode == "image-selection"),
        userActions: SyntheticUserActions(writes: writes, reader: reader),
        contentDisclosures: SyntheticContentDisclosure(),
        conversationMuting: postActions,
        analytics: postActions,
        timelineFeedback: SyntheticTimelineFeedback(store: context.store))
    }

    public func makeCollectionAdapters(context: ServiceBackendContext) -> CollectionBackendAdapters
    {
      CollectionBackendAdapters(
        pinning: SyntheticPinning(writes: writes),
        listFollowing: SyntheticListFollowing(writes: writes),
        membership: SyntheticApprovalCommunityMembership(writes: writes),
        lists: lists,
        listMuting: searchLists,
        listBanners: searchLists,
        customTimelinePreviewer: SyntheticCustomTimelines(service: service),
        syntheticSnifferCandidates: { SyntheticCustomTimelines.candidates(for: $0) })
    }

    public func makeSettingsAdapters(context: ServiceBackendContext) -> SettingsBackendAdapters {
      SettingsBackendAdapters(
        ruleListTransport: SyntheticRuleListHost(),
        notificationFilters: notifications,
        mutedKeywords: notifications,
        searchSafety: searchLists,
        updateChecker: SyntheticAppUpdateChecker())
    }

    public func makePublishingAdapters(
      context: ServiceBackendContext,
      quoteAddress: @escaping @Sendable (PostIdentity, AccountRef) async -> URL?
    ) -> PublishingBackendAdapters {
      let store = context.store
      let writes = writes
      let posts = posts
      let publisher = SyntheticPostPublisher(
        writes: writes, threads: posts, loseCreateAcknowledgement: loseCreateAcknowledgement,
        onCreated: { post, owner in
          let query = QueryIdentity(account: owner.id, timeline: .post, owner: post.postID)
          guard
            let page = await posts.postPage(query: query) ?? writes.choiceImagePage(for: query),
            let batch = try? await page.shape.normalize(
              page.payload, profile: SyntheticTimelines.profile,
              context: NormalizationContext(
                query: query, direction: .refresh,
                responseRevision: "synthetic-created-" + post.postID))
          else { return }
          try? await store.seedCreatedPost(post, entities: batch.entities, owner: owner)
        })
      return PublishingBackendAdapters(
        publishing: publisher,
        threadVerifier: posts,
        pollCards: SyntheticPollCardCreator().cardCapabilities,
        uploads: SyntheticUploadCommands(),
        gifUploads: SyntheticUploadCommands(),
        videoUploads: SyntheticUploadCommands(),
        choiceImageUploads: SyntheticUploadCommands(),
        photoMetadata: SyntheticPhotoMetadata(),
        unsent: SyntheticUnsentPosts(
          service: service,
          behaviour: SyntheticUnsentPosts.Behaviour(rawValue: unsentMode) ?? .success),
        unsentJournal: unsentMode == "local-cleanup" ? { SyntheticUnsentCleanupJournal($0) } : nil)
    }

    public func makeMediaSavingAdapters(context: ServiceBackendContext)
      -> MediaSavingBackendAdapters
    {
      if let systemPhotosVideoFile {
        return MediaSavingBackendAdapters(
          files: SyntheticMediaFiles(videoFile: systemPhotosVideoFile),
          photos: SystemPhotoLibrary(onSave: SyntheticPhotosReceipt.record))
      }
      return MediaSavingBackendAdapters(
        files: SyntheticMediaFiles(
          videoFile: mediaCollection
            ? URL.documentsDirectory.appendingPathComponent("roost-media-fixture/video.mp4") : nil),
        photos: SyntheticPhotoLibrary(
          authorization: photoDenied ? .denied : .notDetermined))
    }
  }

  /// Shared local resources are created once; publishing adapters are still lazy.
  @MainActor public enum DevelopmentReadingConfiguration {
    public static func synthetic(
      service: AccountService, root: URL, attachmentsRoot: URL? = nil,
      extraPosts: Int = 0, networkDrop: Bool = false,
      newPosts: Bool = false, reposts: Bool = false, staleSnapshots: Bool = false,
      mediaCollection: Bool = false, systemPhotosVideoFile: URL? = nil,
      photoDenied: Bool = false, unsentMode: String = "success",
      postActionsMode: String = "success", profileMode: String = "success",
      searchListsMode: String = "success", notificationFiltersMode: String = "success",
      exploreMode: String = "success", loseCreateAcknowledgement: Bool = false,
      scrollBenchProfile: Bool = false
    ) throws -> ReadingConfiguration {
      let backend = try SyntheticServiceBackend(
        service: service, root: root, attachmentsRoot: attachmentsRoot,
        extraPosts: extraPosts, networkDrop: networkDrop, newPosts: newPosts,
        reposts: reposts, mediaCollection: mediaCollection,
        systemPhotosVideoFile: systemPhotosVideoFile, photoDenied: photoDenied,
        unsentMode: unsentMode, postActionsMode: postActionsMode, profileMode: profileMode,
        searchListsMode: searchListsMode, notificationFiltersMode: notificationFiltersMode,
        exploreMode: exploreMode, loseCreateAcknowledgement: loseCreateAcknowledgement,
        scrollBenchProfile: scrollBenchProfile)
      let basePolicy = TimelineCachePolicy.standard
      let cachePolicy =
        staleSnapshots
        ? TimelineCachePolicy(
          readFreshness: 0, retention: basePolicy.retention,
          cleanupInterval: basePolicy.cleanupInterval, byteCapacity: basePolicy.byteCapacity,
          maximumEntryBytes: basePolicy.maximumEntryBytes, memoryEntries: basePolicy.memoryEntries)
        : basePolicy
      return ReadingConfiguration(backend: backend, cachePolicy: cachePolicy)
    }
  }
#endif
