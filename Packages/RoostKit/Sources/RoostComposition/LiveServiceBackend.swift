public import Foundation
import RoostAppleBridges
public import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform

/// Production live backend wired strictly to reviewed X contracts and system platform services.
@MainActor public struct LiveServiceBackend: ServiceBackend {
  public let mode: BackendMode = .live
  public let capabilities: ServiceCapabilities = .live
  public let prewarmsLiveSession: Bool = true

  public init() {}

  public func makeCoreAdapters(context: ServiceBackendContext) -> CoreBackendAdapters {
    let sensitiveJournal = SensitiveSettingsJournal(
      root: context.dataRoot, fence: context.durableReceipts)
    let token = context.durableReceipts.registerRemover { [weak sensitiveJournal] account in
      try await sensitiveJournal?.removeAccount(account)
    }
    context.registerReceiptCleanup(token)
    return CoreBackendAdapters(
      sensitiveMedia: LiveSensitiveMediaSettings(
        context: context.requests,
        journal: sensitiveJournal))
  }

  public func makeTimelineAdapters(context: ServiceBackendContext) -> TimelineBackendAdapters {
    let source = LiveTimelineDataSource(
      context: context.requests,
      catalog: ReviewedTimelineCatalog(),
      customSources: context.customTimelineSources)
    let permissionSource = LiveTimelineDataSource(
      context: context.requests, catalog: DownloadPermissionCatalog())
    return TimelineBackendAdapters(source: source, permissionSource: permissionSource)
  }

  public func makeReadingAdapters(
    context: ServiceBackendContext, reader: TimelineReader
  ) -> ReadingBackendAdapters {
    var translator = LivePostTranslator(
      context: context.requests, catalog: ReviewedTranslationCatalog())
    translator.quota = XTranslationQuota(
      file: context.dataRoot.url.appendingPathComponent("translation-quota.json"))
    let quota = translator.quota
    context.registerReceiptCleanup(
      context.durableReceipts.registerRemover { account in
        await quota.removeAccount(account)
      })
    return ReadingBackendAdapters(
      snoozeTopics: LiveSnoozeTopicSource(
        context: context.plainRequests, catalog: ReviewedSnoozeCatalog()),
      typeahead: LiveTypeaheadSearch(
        context: context.plainRequests, catalog: ReviewedTypeaheadCatalog()),
      gifs: LiveGifSearch(context: context.plainRequests, catalog: ReviewedGifCatalog()),
      translator: translator,
      paths: SystemNetworkPaths(),
      imageTransport: DeferredHTTPTransport { try URLSessionTransport() },
      exploreDiscovery: LiveExploreReads(context: context.requests),
      exploreSettings: LiveExploreSettings(context: context.requests),
      trendFeedback: LiveTrendFeedback(context: context.requests, store: context.store),
      searchLanguages: LiveSearchLanguages(context: context.requests),
      composeCapabilities: LiveComposeCapabilities(context: context.requests))
  }

  public func makeActionAdapters(
    context: ServiceBackendContext, reader: TimelineReader
  ) -> ActionBackendAdapters {
    let requests = context.requests
    let availability = context.availability
    let managementVerifier = LiveThreadPostVerifier(
      context: requests, kind: "post-management-detail", scope: .page, sharing: true)
    let postActions = LivePostActions(context: requests, verifier: managementVerifier)
    let profileEditor: (any OwnProfileEditing)? =
      availability.canEditProfile
      ? LiveOwnProfileEditor(
        context: requests,
        journal: context.profileEditJournal,
        store: context.store,
        cache: context.cache,
        imageUploads: LiveMediaUploadCommands(
          context: context.plainRequests, catalog: ReviewedProfileImageUploadCatalog()),
        imagesAvailable: availability.profileAvatar,
        bannerUploads: LiveMediaUploadCommands(
          context: context.plainRequests, catalog: ReviewedProfileImageUploadCatalog(slot: .banner)),
        bannerAvailable: availability.profileBanner,
        removeBannerAvailable: availability.profileBannerRemoval)
      : nil
    return ActionBackendAdapters(
      following: LiveFollowing(context: requests, catalog: ReviewedFollowCatalog()),
      mutations: LivePostMutations(context: requests, catalog: ReviewedMutationCatalog()),
      pollVotes: LivePollVotes(context: context.pollRequests),
      deletionFactory: {
        LivePostPublisher(context: requests, catalog: ReviewedPublishingCatalog())
      },
      managementVerifier: managementVerifier,
      profileRelationships: LiveProfileRelationships(context: requests),
      profileDetails: LiveProfileDetails(context: requests),
      profileEditor: profileEditor,
      userActions: LiveUserActions(context: requests, reader: reader),
      contentDisclosures: availability.contentDisclosures
        ? LivePostDisclosureManager(context: requests, verifier: managementVerifier) : nil,
      conversationMuting: postActions,
      analytics: postActions,
      timelineFeedback: LiveTimelineFeedback(context: requests, store: context.store),
      reportPosts: availability.canReportPosts
        ? LivePostReportPreparation() : nil,
      replyPermissions: availability.replyPermissions
        ? LiveReplyPermissions(context: requests, verifier: managementVerifier) : nil,
      profilePostPins: availability.profilePostPins
        ? LiveProfilePostPinning(context: requests, verifier: managementVerifier) : nil,
      hiddenReplies: availability.hiddenReplies
        ? LiveHiddenReplies(context: requests, verifier: managementVerifier) : nil)
  }

  public func makeCollectionAdapters(context: ServiceBackendContext) -> CollectionBackendAdapters {
    let requests = context.requests
    let availability = context.availability
    return CollectionBackendAdapters(
      pinning: availability.canPinTimelines
        ? LivePinning(context: requests, catalog: ReviewedPinningCatalog()) : nil,
      listFollowing: availability.canFollowLists
        ? LiveListFollowing(context: requests, catalog: ReviewedListFollowCatalog()) : nil,
      membership: availability.canJoinCommunities
        ? LiveCommunityMembership(context: requests, catalog: ReviewedCommunityMembershipCatalog())
        : nil,
      lists: availability.managesLists
        ? LiveListManagement(
          context: requests, journal: context.listCreationJournal,
          deletionJournal: context.listDeletionJournal)
        : nil,
      listMuting: LiveListAppearance(context: requests),
      listBanners: LiveListBanners(
        context: requests, journal: context.listBannerJournal, wait: context.uploadWait),
      customTimelinePreviewer: LiveCustomTimelinePreviewer(context: requests))
  }

  public func makeSettingsAdapters(context: ServiceBackendContext) -> SettingsBackendAdapters {
    SettingsBackendAdapters(
      ruleListTransport: DeferredHTTPTransport { try URLSessionTransport() },
      notificationFilters: LiveNotificationSettings(context: context.requests),
      mutedKeywords: LiveMutedKeywords(
        context: context.requests, journal: context.mutedKeywordJournal),
      searchSafety: LiveSearchSafety(context: context.requests),
      updateChecker: GitHubReleaseChecker(
        transport: DeferredHTTPTransport { try URLSessionTransport() }))
  }

  public func makePublishingAdapters(
    context: ServiceBackendContext,
    quoteAddress: @escaping @Sendable (PostIdentity, AccountRef) async -> URL?
  ) -> PublishingBackendAdapters {
    let store = context.store
    let publisher = LivePostPublisher(
      context: context.requests,
      catalog: ReviewedPublishingCatalog(),
      quoteAddress: quoteAddress,
      onCreated: { post, delta, owner in
        try? await store.seedCreatedPost(post, entities: delta, owner: owner)
      })
    let liveCards = LivePollCardCreator(context: context.plainRequests)
    return PublishingBackendAdapters(
      publishing: publisher,
      threadVerifier: LiveThreadPostVerifier(context: context.requests),
      pollCards: liveCards.cardCapabilities,
      uploads: LiveMediaUploadCommands(
        context: context.plainRequests, catalog: ReviewedMediaUploadCatalog()),
      gifUploads: LiveMediaUploadCommands(
        context: context.plainRequests, catalog: ReviewedGIFUploadCatalog()),
      videoUploads: LiveMediaUploadCommands(
        context: context.plainRequests, catalog: ReviewedVideoUploadCatalog()),
      choiceImageUploads: LiveMediaUploadCommands(
        context: context.plainRequests, catalog: ReviewedChoiceImageUploadCatalog()),
      photoMetadata: LivePhotoMetadata(
        context: context.requests, catalog: ReviewedPhotoMetadataCatalog()),
      sourceGifs: LiveSourceGifUploads(
        context: context.plainRequests, catalog: ReviewedSourceGIFUploadCatalog()),
      unsent: LiveUnsentPosts(context: context.requests))
  }

  public func makeMediaSavingAdapters(context: ServiceBackendContext) -> MediaSavingBackendAdapters
  {
    MediaSavingBackendAdapters(
      files: DeferredFileDownloader { try URLSessionFileDownloader() },
      photos: SystemPhotoLibrary())
  }
}
