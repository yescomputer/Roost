import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostShare
import RoostUI

@MainActor final class SharedSettingsResources {
  let preferences: PreferencesModel
  let translation: TranslationSettingsModel
  let filterStore: any FilterRuleStoring
  let ruleLists: GitHubRuleLists
  let hardLabor: any HardLaborListFetching
  let storage: CacheStorageModel
  let searchSafetySource: (any SearchSafetyChanging)?
  let notificationSource: (any NotificationSettingsChanging)?
  let keywordSource: (any MutedKeywordManaging)?
  let sensitiveMediaSource: (any SensitiveMediaSettingsChanging)?
  let updates: AppUpdateModel

  init(
    preferences: PreferencesModel,
    translation: TranslationSettingsModel,
    filterStore: any FilterRuleStoring,
    ruleLists: GitHubRuleLists,
    hardLabor: any HardLaborListFetching,
    storage: CacheStorageModel,
    searchSafetySource: (any SearchSafetyChanging)?,
    notificationSource: (any NotificationSettingsChanging)?,
    keywordSource: (any MutedKeywordManaging)?,
    sensitiveMediaSource: (any SensitiveMediaSettingsChanging)?,
    updates: AppUpdateModel
  ) {
    self.preferences = preferences
    self.translation = translation
    self.filterStore = filterStore
    self.ruleLists = ruleLists
    self.hardLabor = hardLabor
    self.storage = storage
    self.searchSafetySource = searchSafetySource
    self.notificationSource = notificationSource
    self.keywordSource = keywordSource
    self.sensitiveMediaSource = sensitiveMediaSource
    self.updates = updates
  }

  func makeServices(owner: AccountRef?, preferences scopedPreferences: PreferencesModel? = nil)
    -> SettingsServices
  {
    SettingsServices(
      preferences: scopedPreferences ?? preferences,
      translation: translation,
      filters: FilterRulesModel(
        store: filterStore, lists: ruleLists, hardLabor: hardLabor, owner: owner),
      storage: storage,
      searchSafety: SearchSafetyModel(source: searchSafetySource, owner: owner),
      notificationFilters: XNotificationFeatures(
        keywords: MutedKeywordsModel(source: keywordSource, owner: owner),
        settings: NotificationFiltersModel(source: notificationSource, owner: owner),
        communities: CommunityNotificationsModel(source: notificationSource, owner: owner)),
      sensitiveMedia: SensitiveMediaSettingsModel(
        source: sensitiveMediaSource, owner: owner, preferences: scopedPreferences ?? preferences),
      updates: updates)
  }
}

extension ReadingAssemblyCore {
  func makeSharedSettings(reading: SharedReadingResources) -> SharedSettingsResources {
    let adapters = backend.makeSettingsAdapters(context: backendContext)
    let rules = GitHubRuleLists(transport: adapters.ruleListTransport)
    let hardLabor: any HardLaborListFetching =
      options.hardLaborSource ?? HardLaborListClient(transport: adapters.ruleListTransport)
    let storage = CacheStorageModel(
      measure: { [maintenance] in await maintenance.usageBreakdown() },
      clear: {
        [
          maintenance, scope, images = reading.images, mediaLayout = reading.mediaLayout,
          translator = reading.sharedTranslator, translationSettings = reading.translationSettings,
        ] in
        await images.clearMemory()
        mediaLayout.clearMemory()
        await translator.clearAllCache()
        let cleared = await maintenance.clear(accounts: Array(scope.accounts.values))
        await translationSettings.refreshCacheCounts()
        return cleared
      })
    return SharedSettingsResources(
      preferences: preferences,
      translation: reading.translationSettings,
      filterStore: options.filterStore ?? FilterRuleStore(persistence: persistence),
      ruleLists: rules,
      hardLabor: hardLabor,
      storage: storage,
      searchSafetySource: adapters.searchSafety,
      notificationSource: adapters.notificationFilters,
      keywordSource: adapters.mutedKeywords,
      sensitiveMediaSource: sensitiveMediaSource,
      updates: AppUpdateModel(checker: adapters.updateChecker))
  }
}
