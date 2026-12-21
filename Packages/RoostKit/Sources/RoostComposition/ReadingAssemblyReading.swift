import Foundation
import RoostAppleBridges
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

@MainActor final class SharedReadingResources {
  let reader: TimelineReader
  let images: ImageLoader
  let gifImages: any ImageLoading
  let network: NetworkStatus
  let preferences: PreferencesModel
  let translationSettings: TranslationSettingsModel
  let sharedTranslator: SharedPostTranslator
  let challenges: ChallengeCenter
  let seen: SeenStore
  let history: ReadingHistoryStore
  let searchHistory: SearchHistoryStore
  let snoozeTopicSource: any SnoozeTopicSource
  let translator: any PostTranslating
  let communityUpdates: CommunityPostUpdates
  let typeahead: (any TypeaheadSearching)?
  let gifs: (any GifSearching)?
  let searchLanguages: (any SearchLanguageReading)?
  let availability: ServiceCapabilities
  let mediaLayout: MediaLayoutModel
  let postDetailPreheat: PostDetailPreheatCoordinator
  let articlePositions: ArticleReadingPositionStore
  let audioSpaces: AudioStreamCoordinator
  let chatCoordinator: ChatCoordinator
  let chatPINStore: ChatPINStore
  let acknowledgeSharedMessage: (@MainActor (UUID) -> Void)?
  let exploreDiscovery: (any ExploreDiscovering)?
  let exploreSettings: (any ExploreSettingsChanging)?
  let trendFeedback: (any TrendFeedbackServing)?
  let composeCapabilities: (any ComposeCapabilitiesReading)?

  init(
    reader: TimelineReader,
    images: ImageLoader,
    gifImages: any ImageLoading,
    network: NetworkStatus,
    preferences: PreferencesModel,
    translationSettings: TranslationSettingsModel,
    sharedTranslator: SharedPostTranslator,
    challenges: ChallengeCenter,
    seen: SeenStore,
    history: ReadingHistoryStore,
    searchHistory: SearchHistoryStore,
    snoozeTopicSource: any SnoozeTopicSource,
    translator: any PostTranslating,
    communityUpdates: CommunityPostUpdates,
    typeahead: (any TypeaheadSearching)?,
    gifs: (any GifSearching)?,
    searchLanguages: (any SearchLanguageReading)?,
    availability: ServiceCapabilities,
    mediaLayout: MediaLayoutModel,
    postDetailPreheat: PostDetailPreheatCoordinator,
    articlePositions: ArticleReadingPositionStore,
    audioSpaces: AudioStreamCoordinator,
    chatCoordinator: ChatCoordinator,
    chatPINStore: ChatPINStore,
    acknowledgeSharedMessage: (@MainActor (UUID) -> Void)?,
    exploreDiscovery: (any ExploreDiscovering)?,
    exploreSettings: (any ExploreSettingsChanging)?,
    trendFeedback: (any TrendFeedbackServing)?,
    composeCapabilities: (any ComposeCapabilitiesReading)? = nil
  ) {
    self.reader = reader
    self.images = images
    self.gifImages = gifImages
    self.network = network
    self.preferences = preferences
    self.translationSettings = translationSettings
    self.sharedTranslator = sharedTranslator
    self.challenges = challenges
    self.seen = seen
    self.history = history
    self.searchHistory = searchHistory
    self.snoozeTopicSource = snoozeTopicSource
    self.translator = translator
    self.communityUpdates = communityUpdates
    self.typeahead = typeahead
    self.gifs = gifs
    self.searchLanguages = searchLanguages
    self.availability = availability
    self.mediaLayout = mediaLayout
    self.postDetailPreheat = postDetailPreheat
    self.articlePositions = articlePositions
    self.audioSpaces = audioSpaces
    self.chatCoordinator = chatCoordinator
    self.chatPINStore = chatPINStore
    self.acknowledgeSharedMessage = acknowledgeSharedMessage
    self.exploreDiscovery = exploreDiscovery
    self.exploreSettings = exploreSettings
    self.trendFeedback = trendFeedback
    self.composeCapabilities = composeCapabilities
  }

  func makeServices(owner: AccountRef?, preferences scopedPreferences: PreferencesModel? = nil)
    -> ReadingServices
  {
    let explore = ExploreFeatures(
      source: exploreDiscovery,
      settings: ExploreSettingsModel(source: exploreSettings, owner: owner),
      locations: ExploreLocationsModel(source: exploreSettings, owner: owner),
      feedback: TrendFeedbackModel(source: trendFeedback, owner: owner),
      glance: ExploreGlanceModel(owner: owner))
    return ReadingServices(
      reader: reader,
      images: images, gifImages: gifImages, network: network,
      preferences: scopedPreferences ?? preferences,
      translationSettings: translationSettings,
      challenges: challenges,
      seen: seen, history: history,
      searchHistory: SearchHistoryModel(
        store: searchHistory, owner: owner, preferences: scopedPreferences ?? preferences),
      snoozeTopics: SnoozeTopicsModel(source: snoozeTopicSource, owner: owner),
      translator: translator,
      communityUpdates: communityUpdates, typeahead: typeahead, gifs: gifs,
      searchLanguages: searchLanguages,
      availability: availability,
      mediaLayout: mediaLayout,
      postDetailPreheat: postDetailPreheat,
      articlePositions: articlePositions,
      chat: ChatModel(
        coordinator: chatCoordinator, pinStore: chatPINStore,
        acknowledgeSharedMessage: acknowledgeSharedMessage, owner: owner),
      audioSpaces: audioSpaces,
      explore: explore,
      composeCapabilities: owner.map {
        ComposeCapabilitiesModel(source: composeCapabilities, owner: $0)
      })
  }
}

extension ReadingAssemblyCore {
  func makeTimelineReader() -> TimelineReader {
    let adapters = backend.makeTimelineAdapters(context: backendContext)
    return TimelineReader(
      store: store, cache: cache, source: adapters.source,
      permissionSource: adapters.permissionSource)
  }
  func makeSharedReading() throws -> SharedReadingResources {
    let adapters = backend.makeReadingAdapters(context: backendContext, reader: reader)
    let network = NetworkStatus(paths: adapters.paths)
    let imageLimits = ImageLimits(
      memoryBytes: ImageLimits.memoryBytes(
        forPhysicalMemory: ProcessInfo.processInfo.physicalMemory))
    let images = try ImageLoader(
      transport: adapters.imageTransport, cache: media,
      authorization: AccountImageAuthorization(service: service),
      limits: imageLimits)
    // A GIF preview never borrows the account's session: its own loader refuses any credential
    // and any host outside the reviewed GIPHY media list.
    let gifImages: any ImageLoading =
      try adapters.gifImages
      ?? ImageLoader(
        transport: adapters.imageTransport, cache: media, authorization: GiphyPreviewAuthorization()
      )
    let acknowledgeSharedMessage: (@MainActor (UUID) -> Void)?
    if let shares {
      acknowledgeSharedMessage = { id in shares.acknowledgeSharedMessage(id) }
    } else {
      acknowledgeSharedMessage = nil
    }
    let configStore = translationConfigStore
    let keyStore = translationKeyStore
    let cloud = cloudTranslator
    let cache = translationCache
    let xTranslator = adapters.translator
    @MainActor final class TranslationSettingsBox {
      weak var model: TranslationSettingsModel?
    }
    let settingsBox = TranslationSettingsBox()
    let routing = RoutingPostTranslator(
      xTranslator: xTranslator,
      cloudTranslator: cloud,
      configuration: { [configStore, settingsBox] in
        if let current = await MainActor.run(body: { settingsBox.model?.configuration }) {
          return current
        }
        return (try? await configStore.load()) ?? .default
      })
    let sharedTranslator = SharedPostTranslator(source: routing, persistentCache: cache)
    let translationSettings = TranslationSettingsModel(
      configStore: configStore,
      keyStore: keyStore,
      tester: cloud,
      clearCacheForProvider: { providerKey in
        await sharedTranslator.clearCache(forProviderKey: providerKey)
      },
      clearAllCache: {
        await sharedTranslator.clearAllCache()
      },
      countCacheEntries: { providerKey in
        await sharedTranslator.cachedEntryCount(providerKey: providerKey)
      })
    if let live = xTranslator as? LivePostTranslator {
      translationSettings.quota = live.quota
    }
    settingsBox.model = translationSettings
    return SharedReadingResources(
      reader: reader,
      images: images, gifImages: gifImages, network: network, preferences: preferences,
      translationSettings: translationSettings,
      sharedTranslator: sharedTranslator,
      challenges: challenges,
      seen: seen, history: history, searchHistory: SearchHistoryStore(persistence: persistence),
      snoozeTopicSource: adapters.snoozeTopics,
      translator: sharedTranslator,
      communityUpdates: communityUpdates, typeahead: adapters.typeahead, gifs: adapters.gifs,
      searchLanguages: adapters.searchLanguages,
      availability: availability,
      mediaLayout: MediaLayoutModel(store: mediaLayouts),
      postDetailPreheat: PostDetailPreheatCoordinator(),
      articlePositions: ArticleReadingPositionStore(),
      audioSpaces: audioSpaces,
      chatCoordinator: chatCoordinator,
      chatPINStore: chatPINStore,
      acknowledgeSharedMessage: acknowledgeSharedMessage,
      exploreDiscovery: adapters.exploreDiscovery,
      exploreSettings: adapters.exploreSettings,
      trendFeedback: adapters.trendFeedback,
      composeCapabilities: adapters.composeCapabilities)
  }
}
