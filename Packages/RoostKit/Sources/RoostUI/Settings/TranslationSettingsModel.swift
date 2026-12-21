public import Foundation
public import Observation
public import RoostDomain

public enum TranslationTestState: Sendable, Equatable {
  case idle
  case testing
  case succeeded(sample: String, translated: String, detectedSource: String?, providerName: String)
  case failed(PostTranslationError)
}

/// Manages the global translation service registry, active selection, explicit per-destination
/// authorization, Keychain API key presence, synthetic configuration tests, and per-service cache
/// clearing. Plaintext API keys are never retained in observed state.
@MainActor @Observable
public final class TranslationSettingsModel {
  private(set) var pause: XTranslationQuota.Pause?
  @ObservationIgnored private var pauseTask: Task<Void, Never>?
  package var quota: XTranslationQuota? {
    didSet {
      pauseTask?.cancel()
      guard let pauses = quota?.pauses else { return }
      pauseTask = Task { [weak self] in
        for await pause in pauses {
          guard !Task.isCancelled else { return }
          self?.pause = pause
        }
      }
    }
  }

  func dismissPause(_ value: XTranslationQuota.Pause) {
    if pause == value { pause = nil }
  }

  deinit { pauseTask?.cancel() }
  public private(set) var configuration: TranslationServiceConfiguration = .default
  /// Service IDs that currently have a non-empty API key saved in local Keychain.
  public private(set) var configuredKeyIDs: Set<UUID> = []
  public private(set) var loadState: PreferencesLoadState = .idle
  public private(set) var saving = false
  public private(set) var writeFailed = false
  public private(set) var testState: TranslationTestState = .idle
  public private(set) var cacheEntryCounts: [String: Int] = [:]
  public private(set) var totalCachedEntries: Int = 0
  public private(set) var clearingCache = false

  @ObservationIgnored private let configStore: any TranslationConfigurationStoring
  @ObservationIgnored private let keyStore: any TranslationAPIKeyStoring
  @ObservationIgnored private let tester: any CloudTranslationTesting
  @ObservationIgnored private let clearCacheForProvider: (@Sendable (String) async -> Void)?
  @ObservationIgnored private let clearAllCacheHandler: (@Sendable () async -> Void)?
  @ObservationIgnored private let countCacheEntries: (@Sendable (String?) async -> Int)?

  public init(
    configStore: any TranslationConfigurationStoring,
    keyStore: any TranslationAPIKeyStoring,
    tester: any CloudTranslationTesting,
    clearCacheForProvider: (@Sendable (String) async -> Void)? = nil,
    clearAllCache: (@Sendable () async -> Void)? = nil,
    countCacheEntries: (@Sendable (String?) async -> Int)? = nil
  ) {
    self.configStore = configStore
    self.keyStore = keyStore
    self.tester = tester
    self.clearCacheForProvider = clearCacheForProvider
    self.clearAllCacheHandler = clearAllCache
    self.countCacheEntries = countCacheEntries
  }

  public var selectedService: CloudTranslationService? {
    configuration.selectedCloudService
  }

  public var isUsingCloudService: Bool {
    configuration.automatic.isCloud
  }

  public var activeProviderKey: String {
    configuration.effectiveProviderKey
  }

  public var activeConfigurationFingerprint: String {
    configuration.effectiveConfigurationFingerprint
  }

  public var activeProviderDisplayName: String {
    selectedService?.displayName ?? (configuration.automatic == .strato ? "X · Strato" : "X · Grok")
  }

  public func hasKey(for serviceID: UUID) -> Bool {
    configuredKeyIDs.contains(serviceID)
  }

  /// True when the active selection is a cloud service that is valid, has a saved Keychain key,
  /// and is explicitly authorized for its current destination endpoint.
  public var isActiveCloudServiceReadyForAuto: Bool {
    guard let service = selectedService else { return false }
    return service.isValidConfiguration
      && service.isAuthorizedForCurrentDestination
      && configuredKeyIDs.contains(service.id)
  }

  var articleServiceReady: Bool {
    let key = configuration.articleProviderKey
    if key == RoostDomain.Translation.deviceArticleProvider { return true }
    guard let service = configuration.service(forProviderKey: key) else { return false }
    return service.isValidConfiguration && service.isAuthorizedForCurrentDestination
      && hasKey(for: service.id)
  }

  @discardableResult
  func selectArticleService(
    _ selection: ArticleTranslationSelection, authorizing destination: String? = nil
  ) async -> Bool {
    guard loadState == .ready, !saving else { return false }
    var next = configuration
    if case .cloud(let id) = selection {
      guard let index = next.services.firstIndex(where: { $0.id == id }),
        next.services[index].isValidConfiguration, hasKey(for: id)
      else { return false }
      if let destination {
        guard next.services[index].normalizedDestination == destination else { return false }
        next.services[index].authorizedDestination = destination
      }
      guard next.services[index].isAuthorizedForCurrentDestination else { return false }
    }
    next.articleSelection = selection
    return await persist(next)
  }

  /// Loads persisted non-secret service metadata and Keychain key-presence flags.
  /// Pass `includeCacheCounts: false` on the launch path so reading disk cache shards stays off
  /// cold start; Translation settings refreshes counts on demand.
  public func load(includeCacheCounts: Bool = true) async {
    guard loadState != .loading else { return }
    loadState = .loading
    do {
      let loaded = try await configStore.load()
      var keyIDs: Set<UUID> = []
      for service in loaded.services {
        if await keyStore.hasKey(for: service.id) {
          keyIDs.insert(service.id)
        }
      }
      configuration = loaded
      configuredKeyIDs = keyIDs
      loadState = .ready
      writeFailed = false
      if includeCacheCounts {
        await refreshCacheCounts()
      }
    } catch {
      loadState = .failed
    }
  }

  public func refreshCacheCounts() async {
    guard let countCacheEntries else { return }
    var counts: [String: Int] = [:]
    counts[RoostDomain.Translation.xProvider] = await countCacheEntries(
      RoostDomain.Translation.xProvider)
    counts[RoostDomain.Translation.stratoProvider] = await countCacheEntries(
      RoostDomain.Translation.stratoProvider)
    counts[RoostDomain.Translation.deviceArticleProvider] = await countCacheEntries(
      RoostDomain.Translation.deviceArticleProvider)
    for service in configuration.services {
      counts[service.providerKey] = await countCacheEntries(service.providerKey)
    }
    cacheEntryCounts = counts
    totalCachedEntries = await countCacheEntries(nil)
  }

  func select(_ value: TranslationServiceSelection, manual: Bool) async {
    guard loadState == .ready, !saving else { return }
    if case .cloud(let id) = value {
      guard let service = configuration.services.first(where: { $0.id == id }),
        service.isAuthorizedForCurrentDestination, service.isValidConfiguration, hasKey(for: id)
      else { return }
    }
    var next = configuration
    if manual { next.manual = value } else { next.automatic = value }
    _ = await persist(next)
  }

  /// Selects X or a configured cloud service for posts without automatic cross-provider fallback.
  @discardableResult
  public func select(_ selection: TranslationServiceSelection) async -> Bool {
    var next = configuration
    if case .cloud(let id) = selection {
      guard next.services.contains(where: { $0.id == id }) else { return false }
    }
    next.selectBoth(selection)
    return await persist(next)
  }

  /// Adds or updates a cloud service. Any change to the normalized destination clears prior
  /// authorization automatically so the user must re-authorize the new endpoint.
  @discardableResult
  public func saveService(
    _ service: CloudTranslationService,
    apiKey: String?,
    clearKey: Bool = false,
    selectAfterSave: Bool = false
  ) async -> Bool {
    let reconciled = service.reconcilingAuthorization()
    guard reconciled.isValidConfiguration else {
      writeFailed = true
      return false
    }
    saving = true
    writeFailed = false
    defer { saving = false }

    do {
      let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
      if clearKey {
        try await keyStore.removeKey(for: reconciled.id)
      } else if let trimmedKey, !trimmedKey.isEmpty {
        try await keyStore.saveKey(trimmedKey, for: reconciled.id)
      }
      var next = configuration
      if let index = next.services.firstIndex(where: { $0.id == reconciled.id }) {
        next.services[index] = reconciled
      } else {
        next.services.append(reconciled)
      }
      if selectAfterSave {
        next.selectBoth(.cloud(reconciled.id))
      }
      try await configStore.save(next)
      configuration = next
      if await keyStore.hasKey(for: reconciled.id) {
        configuredKeyIDs.insert(reconciled.id)
      } else {
        configuredKeyIDs.remove(reconciled.id)
      }
      if loadState != .ready { loadState = .ready }
      await refreshCacheCounts()
      return true
    } catch {
      writeFailed = true
      return false
    }
  }

  /// Explicitly authorizes sending post text to `serviceID`'s exact current destination URL.
  @discardableResult
  public func authorizeService(
    _ serviceID: UUID, select: Bool = false, expectedDestination: String? = nil
  ) async -> Bool {
    guard let index = configuration.services.firstIndex(where: { $0.id == serviceID }),
      let destination = configuration.services[index].normalizedDestination,
      expectedDestination == nil || destination == expectedDestination
    else { return false }
    var next = configuration
    next.services[index].authorizedDestination = destination
    if select {
      next.selectBoth(.cloud(serviceID))
    }
    return await persist(next)
  }

  /// Revokes transmission authorization for `serviceID`.
  @discardableResult
  public func revokeAuthorization(_ serviceID: UUID) async -> Bool {
    guard let index = configuration.services.firstIndex(where: { $0.id == serviceID }) else {
      return false
    }
    var next = configuration
    next.services[index].authorizedDestination = nil
    return await persist(next)
  }

  /// Deletes a cloud service, removes its Keychain API key, clears its cached translations, and
  /// switches selection back to built-in X if it was active.
  @discardableResult
  public func deleteService(_ serviceID: UUID) async -> Bool {
    guard let existing = configuration.services.first(where: { $0.id == serviceID }) else {
      return false
    }
    saving = true
    writeFailed = false
    defer { saving = false }
    do {
      try await keyStore.removeKey(for: serviceID)
      var next = configuration
      next.services.removeAll { $0.id == serviceID }
      if next.articleSelection == .cloud(serviceID) {
        next.articleSelection = .apple
      }
      if next.automatic == .cloud(serviceID) { next.automatic = .strato }
      if next.manual == .cloud(serviceID) { next.manual = .x }
      if next.selection == .cloud(serviceID) {
        next.selection = .x
      }
      try await configStore.save(next)
      configuration = next
      configuredKeyIDs.remove(serviceID)
      await clearCacheForProvider?(existing.providerKey)
      await refreshCacheCounts()
      return true
    } catch {
      writeFailed = true
      return false
    }
  }

  /// Runs an explicit configuration test against a fixed synthetic sample post.
  public func testService(
    _ service: CloudTranslationService,
    unsavedAPIKey: String?,
    targetLanguage: String
  ) async {
    testState = .testing
    let sample = TranslationPrompt.syntheticSampleText(forTarget: targetLanguage)
    let result = await tester.testConfiguration(
      service, apiKey: unsavedAPIKey, targetLanguage: targetLanguage)
    switch result {
    case .success(let translation):
      testState = .succeeded(
        sample: sample,
        translated: translation.text,
        detectedSource: translation.detectedSource,
        providerName: translation.providerDisplayName ?? service.displayName)
    case .failure(let error):
      testState = .failed(error)
    }
  }

  public func resetTestState() {
    testState = .idle
  }

  public func clearCache(forProviderKey providerKey: String) async {
    guard !clearingCache else { return }
    clearingCache = true
    defer { clearingCache = false }
    await clearCacheForProvider?(providerKey)
    await refreshCacheCounts()
  }

  public func clearAllCache() async {
    guard !clearingCache else { return }
    clearingCache = true
    defer { clearingCache = false }
    await clearAllCacheHandler?()
    await refreshCacheCounts()
  }

  private func persist(_ next: TranslationServiceConfiguration) async -> Bool {
    saving = true
    writeFailed = false
    defer { saving = false }
    do {
      try await configStore.save(next)
      configuration = next
      if loadState != .ready { loadState = .ready }
      return true
    } catch {
      writeFailed = true
      return false
    }
  }
}
