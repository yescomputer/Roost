#if canImport(UIKit)
  import RoostApplication
  public import RoostUI
  import RoostAppleBridges
  import RoostDiagnostics
  public import Foundation
  public import Observation
  import RoostCredentials
  import RoostDomain
  import RoostIdentity
  import RoostLive
  import RoostPersistence
  import RoostShare
  import UIKit
  public import RoostPlatform

  @MainActor @Observable
  public final class ApplicationModel {
    public var state: ApplicationLoadState { startup.state }
    public var loadStage: ApplicationLoadStage { startup.stage }
    public private(set) var service: AccountService?
    public private(set) var reading: ReadingEnvironment?
    public private(set) var preferences: PreferencesModel?
    /// A synthetic navigation seed, waiting for the root view in UI tests.
    public private(set) var pendingRoute: URL?
    public let usesSyntheticLogin: Bool
    #if DEBUG
      var debugLogin: CompositionDebugLoginConfiguration { configuration.debugLogin }
      var debugProbeSink: DebugProbeSink { configuration.debugProbeSink }
    #endif
    @ObservationIgnored private let testRunID: UUID?
    @ObservationIgnored private let configuration: ApplicationConfiguration
    @ObservationIgnored let metricArchive: MetricArchive
    @ObservationIgnored let diagnosticExporter: DiagnosticBundleExporter
    @ObservationIgnored private let metricSubscriber: MetricSubscriber
    private let startup = ApplicationStartup()
    @ObservationIgnored private var didRunStartupHooks = false
    @ObservationIgnored private var didPrepareStore = false
    @ObservationIgnored private var accountSyncTask: Task<Void, Never>?
    @ObservationIgnored private var postReadyMaintenanceTask: Task<Void, Never>?

    deinit {
      accountSyncTask?.cancel()
      postReadyMaintenanceTask?.cancel()
    }

    public init(configuration: ApplicationConfiguration = .production) {
      LaunchMilestone.start()
      self.configuration = configuration
      testRunID = configuration.namespaceID
      usesSyntheticLogin = configuration.usesSyntheticLogin
      pendingRoute = configuration.pendingRoute
      let metricDirectory = URL.applicationSupportDirectory.appendingPathComponent(
        testRunID.map { "Roost-UI-Tests/\($0.uuidString)/metrics" } ?? "Roost/metrics",
        isDirectory: true)
      let archive = MetricArchive(directory: metricDirectory)
      metricArchive = archive
      metricSubscriber = MetricSubscriber(archive: archive)
      let authorization: any DiagnosticExportAuthorizing =
        configuration.diagnosticAuthorization ?? DiagnosticExportAuthorization()
      let os = ProcessInfo.processInfo.operatingSystemVersion
      let family: DiagnosticSystemInfo.DeviceFamily
      switch UIDevice.current.userInterfaceIdiom {
      case .phone: family = .phone
      case .pad: family = .tablet
      case .mac: family = .computer
      default: family = .unknown
      }
      #if targetEnvironment(simulator)
        let simulator = true
      #else
        let simulator = false
      #endif
      diagnosticExporter = DiagnosticBundleExporter(
        archive: archive, directory: metricDirectory.appendingPathComponent("exports"),
        authorization: authorization,
        info: DiagnosticSystemInfo(
          platform: .iOS,
          operatingSystem: [os.majorVersion, os.minorVersion, os.patchVersion],
          appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String,
          appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
          simulator: simulator, deviceFamily: family,
          processorCount: ProcessInfo.processInfo.processorCount,
          physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory, testRun: testRunID != nil))
    }

    public func startTelemetry() {
      // Test namespaces never consume a production MetricKit delivery.
      if testRunID == nil { metricSubscriber.start() }
    }

    public func takePendingRoute() -> URL? {
      defer { pendingRoute = nil }
      return pendingRoute
    }

    public func cancelStartup() { startup.cancel() }

    public func start(retry: Bool = false) async {
      await startup.run(retry: retry) { [weak self] in
        guard let self else { throw CancellationError() }
        let database: URL?
        let keychainService: String
        let pointer: ActiveAccountPointer
        if let testRunID {
          let runDirectory = URL.applicationSupportDirectory.appendingPathComponent(
            "Roost-UI-Tests/\(testRunID.uuidString)", isDirectory: true)
          database = runDirectory.appendingPathComponent("roost.store")
          keychainService = RoostAppIdentity.testNamespace(testRunID)
          pointer = ActiveAccountPointer.file(
            at: runDirectory.appendingPathComponent("active-account-v1.json"))
          if usesSyntheticLogin {
            try FileManager.default.createDirectory(
              at: runDirectory, withIntermediateDirectories: true)
            let marker = try JSONEncoder().encode([
              "kind": "synthetic-ui-test",
              "runID": testRunID.uuidString,
            ])
            try marker.write(
              to: runDirectory.appendingPathComponent("synthetic-run-v1.json"), options: .atomic)
          }
        } else {
          database = nil
          keychainService = KeychainStore.credentialsService
          pointer = ActiveAccountPointer(defaults: .standard)
        }
        if !didPrepareStore {
          didPrepareStore = true
          await configuration.beforeOpeningStore?()
        }
        try Task.checkCancellation()
        let persistence = try await PersistenceActor.open(url: database)
        try Task.checkCancellation()
        startup.advance(to: .accounts)
        let sharedChatPINStore: ChatPINStore? = testRunID == nil ? ChatPINStore() : nil
        let dataRoot: ApplicationSupportRoot =
          if let database {
            testRunID != nil
              ? try ApplicationSupportRoot.temporaryForTesting(database.deletingLastPathComponent())
              : try ApplicationSupportRoot.validated(database.deletingLastPathComponent())
          } else {
            try ApplicationSupportRoot.production()
          }
        let cacheRoot = URL.cachesDirectory.appendingPathComponent(
          testRunID.map { "Roost-UI-Tests/" + $0.uuidString } ?? "Roost")
        let sharedAttachmentStore = AttachmentStore(root: dataRoot.url, gated: true)
        let durableReceipts = DurableAccountReceipts(root: dataRoot)
        let service = AccountService(
          persistence: persistence,
          vault: CredentialVault(store: KeychainStore(service: keychainService)),
          pointer: pointer,
          webContexts: WebKitContextStore(),
          ownsAllWebContexts: WebContextCleanupPolicy.ownsAllStores(
            hasIsolatedNamespace: testRunID != nil),
          chatPINStore: sharedChatPINStore,
          attachments: sharedAttachmentStore,
          durableReceipts: durableReceipts,
          defaultCacheRoot: cacheRoot)
        try await service.start()
        try Task.checkCancellation()
        let assembly =
          try configuration.reading?(
            service, cacheRoot, database?.deletingLastPathComponent()) ?? .production
        let requestAssembly = try ReadingAssemblyRequests(
          service: service, configuration: assembly, cacheRoot: cacheRoot)
        do {
          if let snapshot = service.current { await requestAssembly.synchronize(snapshot) }
          try Task.checkCancellation()
          startup.advance(to: .preferences)
          let preferenceStore = PreferenceStore(persistence: persistence)
          let preferences = PreferencesModel(store: preferenceStore)
          await preferences.loadDevice()
          try Task.checkCancellation()
          let nativeShareID = configuration.nativeShareID
          // Ordinary test namespaces keep their own inbox.
          let shareInbox =
            testRunID == nil || nativeShareID != nil
            ? ShareInbox.shared()
            : database.map { ShareInbox(container: $0.deletingLastPathComponent()) }
          if let shareInbox { configuration.prepareShareInbox?(shareInbox) }
          let reading = try ReadingEnvironment(
            persistence: persistence, service: service, root: cacheRoot, preferences: preferences,
            options: ReadingAssemblyOptions(
              attachmentsRoot: database?.deletingLastPathComponent(),
              dataRoot: dataRoot,
              shareInbox: shareInbox, shareItemIDs: nativeShareID.map { Set([$0]) },
              configuration: assembly, sharedChatPINStore: sharedChatPINStore,
              sharedAttachmentStore: sharedAttachmentStore,
              sharedDurableReceipts: durableReceipts),
            requestAssembly: requestAssembly)
          await reading.settings.translation?.load(includeCacheCounts: false)
          try await configuration.afterReading?(metricArchive)
          try Task.checkCancellation()
          // Publish only a complete attempt. Failed/cancelled attempts expose no partial service
          // and cannot leave a nonnil service that prevents the next explicit retry.
          // Bind initial in-memory scopes synchronously before publishing `.ready`, then give the
          // active account's initial local preference and filter reads up to one frame to settle
          // so the first layout renders the real home view instead of a loading shell. Full disk
          // maintenance and remote sensitive-media refreshes run asynchronously in
          // `accountSyncTask`.
          if let snapshot = service.current {
            reading.bindInitialSnapshot(snapshot)
            do {
              try await reading.waitForInitialActiveAccountRead()
              try Task.checkCancellation()
            } catch {
              reading.invalidateScopes()
              throw error
            }
          }
          self.preferences = preferences
          self.reading = reading
          self.service = service
          accountSyncTask?.cancel()
          accountSyncTask = Task { [weak self, service, reading] in
            let stream = await service.snapshots()
            for await snapshot in stream {
              guard !Task.isCancelled, self != nil else { return }
              await reading.synchronize(snapshot)
            }
          }
        } catch {
          for account in service.current?.accounts ?? [] {
            await requestAssembly.webClient.discard(account.id)
          }
          throw error
        }
      }
      if state == .ready, let reading, let service {
        if !didRunStartupHooks {
          didRunStartupHooks = true
          await configuration.afterReady?(reading, service)
        }
        schedulePostReadyMaintenanceIfNeeded()
      }
    }

    /// Runs deferred post-ready maintenance (orphan WebKit sweep + pending list-banner file
    /// cleanup) sharing one in-flight task across windows so secondary scenes never cancel
    /// running cleanup and foreground transitions can retry transient failures.
    public func schedulePostReadyMaintenanceIfNeeded() {
      guard state == .ready, let reading, let service, postReadyMaintenanceTask == nil else {
        return
      }
      postReadyMaintenanceTask = Task { [weak self, service, reading] in
        defer { self?.postReadyMaintenanceTask = nil }
        guard !Task.isCancelled, self != nil else { return }
        await service.sweepOrphanWebContextsIfNeeded()
        guard !Task.isCancelled, self != nil else { return }
        await reading.retryPendingListBannerCleanupIfNeeded()
      }
    }

  }
#endif
