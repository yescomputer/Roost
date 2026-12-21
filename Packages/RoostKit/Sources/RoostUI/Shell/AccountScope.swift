public import Observation
public import RoostDomain
public import RoostIdentity

/// Immutable account-scoped feature bundle bound to a single `AccountRef` session generation.
///
/// Created by `AccountSessionCoordinator` when an account enters the ready session set and
/// destroyed only when that account's session generation rotates, signs out, or is removed.
/// Switching the main window's active account does not mutate or destroy another signed-in
/// account's scope, enabling simultaneous iPad post windows across different accounts.
@MainActor @Observable public final class AccountScope: ReadingFeaturesProviding {
  public let owner: AccountRef?
  public let tabCustomizationKey: String
  public let availability: ServiceCapabilities
  public let reading: ReadingServices
  public let settings: SettingsServices
  public let actions: PostActionServices
  public let collections: CollectionServices
  public let drafts: DraftResources
  public let mediaSaving: MediaSavingServices
  public private(set) var isInvalidated = false
  @ObservationIgnored private let resolvePublishing: () -> PublishingServices
  @ObservationIgnored private let resolveCachedPublishing: () -> PublishingServices?
  @ObservationIgnored private let importSharesHandler:
    @MainActor (AccountRef, Bool) async -> ShareImportReport?
  @ObservationIgnored private let maintainCachesHandler: @MainActor () async -> Void

  public var publishing: PublishingServices { resolvePublishing() }
  public var cachedPublishing: PublishingServices? { resolveCachedPublishing() }

  public func importShares(into account: AccountRef, includeMessages: Bool) async
    -> ShareImportReport?
  {
    await importSharesHandler(account, includeMessages)
  }

  public func maintainCaches() async {
    await maintainCachesHandler()
  }

  package init(
    owner: AccountRef?,
    tabCustomizationKey: String,
    availability: ServiceCapabilities,
    reading: ReadingServices,
    settings: SettingsServices,
    actions: PostActionServices,
    collections: CollectionServices,
    drafts: DraftResources,
    mediaSaving: MediaSavingServices,
    publishing: @escaping () -> PublishingServices,
    cachedPublishing: @escaping () -> PublishingServices?,
    importShares: @escaping @MainActor (AccountRef, Bool) async -> ShareImportReport?,
    maintainCaches: @escaping @MainActor () async -> Void
  ) {
    self.owner = owner
    self.tabCustomizationKey = tabCustomizationKey
    self.availability = availability
    self.reading = reading
    self.settings = settings
    self.actions = actions
    self.collections = collections
    self.drafts = drafts
    self.mediaSaving = mediaSaving
    resolvePublishing = publishing
    resolveCachedPublishing = cachedPublishing
    importSharesHandler = importShares
    maintainCachesHandler = maintainCaches
    if settings.preferences.isAccountScoped {
      settings.preferences.select(owner)
    }
  }

  /// Tears down every account-scoped UI model in this scope so no in-flight task can land
  /// after the session generation rotates, signs out, or is removed.
  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    if settings.preferences.isAccountScoped {
      settings.preferences.select(nil)
    }
    settings.filters.invalidate()
    settings.searchSafety.invalidate()
    settings.notificationFilters.keywords.invalidate()
    settings.notificationFilters.settings.invalidate()
    settings.notificationFilters.communities.invalidate()
    settings.sensitiveMedia.invalidate()
    actions.invalidate()
    reading.snoozeTopics.invalidate()
    reading.explore?.settings.invalidate()
    reading.explore?.locations.invalidate()
    reading.explore?.feedback.invalidate()
    reading.explore?.glance.invalidate()
    reading.searchHistory.invalidate()
    reading.chat.invalidate()
    reading.composeCapabilities?.invalidate()
    collections.listFollows.invalidate()
    collections.listAppearance.invalidate()
    collections.listManagement.invalidate()
    collections.memberships.invalidate()
    collections.pinning.invalidate()
    collections.customTimelines.invalidate()
    mediaSaving.operations.invalidate()
  }
}
