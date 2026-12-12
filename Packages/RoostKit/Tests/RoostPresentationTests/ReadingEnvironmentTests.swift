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
import RoostProtocol
import RoostSynthetic
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostComposition
@testable import RoostUI

private func isOnMainThread() -> Bool { Thread.isMainThread }

actor AssemblySecrets: SecretStore {
  private var values: [SecretKey: Data] = [:]
  nonisolated var supportsAtomicCommitBarrier: Bool { true }
  func read(_ key: SecretKey) -> Data? { values[key] }
  func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
    try replace(key, expected: expected, value: value) { perform in try perform() }
  }
  func replace(
    _ key: SecretKey, expected: Data?, value: Data?,
    commitBarrier: @Sendable (() throws -> Void) throws -> Void
  ) throws {
    try commitBarrier {
      guard values[key] == expected else { throw SecretStoreError.changed }
      values[key] = value
    }
  }
}

@MainActor final class AssemblyWebContexts: WebContextStore {
  var contexts: Set<UUID> = []
  func identifiers() -> [UUID] { Array(contexts) }
  func remove(_ contextID: UUID) { contexts.remove(contextID) }
}

@MainActor final class AssemblyEvents {
  var publicationCount = 0
  var mediaSavingCount = 0
  func record(_ event: ReadingAssemblyEvent) {
    switch event {
    case .publishing: publicationCount += 1
    case .mediaSaving: mediaSavingCount += 1
    }
  }
}

private actor AssemblyMaterialPages: WebClientPageLoading {
  nonisolated let entered = AsyncStream<AccountRef>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private(set) var loads: [AccountRef] = []
  private(set) var scriptLoads = 0
  private let holding: Bool
  private var gate: CheckedContinuation<Void, Never>?
  init(holding: Bool = false) { self.holding = holding }
  func release() {
    gate?.resume()
    gate = nil
  }
  func homePage(owner: AccountRef, profile: BrowserProfile) async -> String {
    loads.append(owner)
    if holding {
      await withCheckedContinuation { continuation in
        gate = continuation
        entered.continuation.yield(owner)
      }
    } else {
      entered.continuation.yield(owner)
    }
    return """
      <script src="https://abs.twimg.com/responsive-web/client-web/main.0123abcd.js"></script>
      <script>window.__INITIAL_STATE__={"session":{"user_id":"\(owner.id.userID)"}};</script>
      """
  }
  func script(_ url: URL, profile: BrowserProfile) -> String {
    scriptLoads += 1
    return #"x="Bearer AAAAAAAAAAAAAAAAAAAAASYNTHETIC%3DWebClient01234567890123456789";"#
  }
}

@MainActor struct AssemblyFixture {
  let persistence: PersistenceActor
  let service: AccountService
  let contexts: AssemblyWebContexts
  let base: URL
  let events: AssemblyEvents
  let environment: ReadingEnvironment

  static func make(
    factory: ((ReadingAssemblyCore) -> PublishingServices)? = nil,
    configuration: ReadingConfiguration? = nil, pages: (any WebClientPageLoading)? = nil,
    preferenceStore: ((PersistenceActor) -> any PreferenceStoring)? = nil,
    filterStore: ((PersistenceActor) -> any FilterRuleStoring)? = nil,
    hardLaborSource: (any HardLaborListFetching)? = nil,
    signInAccounts: Bool = true
  ) async throws -> Self {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let base = URL.temporaryDirectory.appendingPathComponent("Roost-assembly-\(UUID())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let attachmentsDir = base.appendingPathComponent("attachments")
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(attachmentsDir)
    let sharedAttachmentStore = AttachmentStore(root: attachmentsDir, gated: true)
    let durableReceipts = DurableAccountReceipts(root: dataRoot)
    let contexts = AssemblyWebContexts()
    let service = AccountService(
      persistence: persistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(), webContexts: contexts,
      ownsAllWebContexts: false, attachments: sharedAttachmentStore,
      durableReceipts: durableReceipts)
    try await service.start()
    if signInAccounts {
      try await signIn("100101", service: service, contexts: contexts)
      try await signIn("100102", service: service, contexts: contexts)
      try await service.select(AccountID(userID: "100101"))
    }
    let configuration =
      try configuration
      ?? DevelopmentReadingConfiguration.synthetic(
        service: service, root: base.appendingPathComponent("cache"),
        attachmentsRoot: attachmentsDir)
    let requests = try ReadingAssemblyRequests(
      service: service, configuration: configuration, pages: pages)
    await requests.synchronize(try #require(service.current))
    let store: any PreferenceStoring =
      preferenceStore?(persistence) ?? PreferenceStore(persistence: persistence)
    let preferences = PreferencesModel(store: store)
    await preferences.loadDevice()
    let events = AssemblyEvents()
    let options = ReadingAssemblyOptions(
      attachmentsRoot: attachmentsDir, dataRoot: dataRoot, configuration: configuration,
      mediaSaveDirectory: base.appendingPathComponent("saves"),
      filterStore: filterStore?(persistence),
      hardLaborSource: hardLaborSource,
      sharedAttachmentStore: sharedAttachmentStore,
      sharedDurableReceipts: durableReceipts)
    let environment = try ReadingEnvironment(
      persistence: persistence, service: service, root: base.appendingPathComponent("cache"),
      preferences: preferences,
      options: options, requestAssembly: requests, constructed: events.record,
      publishingFactory: factory)
    return Self(
      persistence: persistence, service: service, contexts: contexts, base: base,
      events: events, environment: environment)
  }

  static func signIn(
    _ userID: String, service: AccountService, contexts: AssemblyWebContexts,
    target: AccountID? = nil
  ) async throws {
    let lease = try await service.beginLogin(target: target)
    contexts.contexts.insert(lease.contextID)
    let candidate = try WebIdentity.candidate(
      cookies: [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
        CookieRecord(name: "twid", value: "u%3D" + userID, domain: ".x.com"),
      ],
      profile: BrowserProfile(
        userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
      at: #require(URL(string: "https://x.com/home")))
    try await service.completeLogin(candidate, lease: lease)
  }

  func currentOwner() throws -> AccountRef {
    let snapshot = try #require(service.current)
    return try #require(snapshot.accounts.first { $0.id == snapshot.activeAccount }?.reference)
  }
  func synchronize() async throws { await environment.synchronize(try #require(service.current)) }
  func clean() {
    try? FileManager.default.removeItem(at: base)
  }
}

private enum AssemblyTestError: Error { case unexpected }

private actor AssemblyUploadGate: MediaUploadCommands {
  nonisolated let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private var continuation: CheckedContinuation<Void, Never>?
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  {
    entered.continuation.yield(())
    await withCheckedContinuation { continuation = $0 }
    try Task.checkCancellation()
    return "never-uploaded"
  }
  func release() {
    continuation?.resume()
    continuation = nil
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) async throws {
    throw AssemblyTestError.unexpected
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    throw AssemblyTestError.unexpected
  }
  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    throw AssemblyTestError.unexpected
  }
}

private actor AssemblyPublisher: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  private(set) var creates = 0
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard = request else { throw PublishingError.unavailable }
    try await beforeSend()
    creates += 1
    onDispatched()
    return PostIdentity(postID: "synthetic-unexpected-create")
  }
}

private struct AssemblyVerifier: ThreadPostVerifying {
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    throw AssemblyTestError.unexpected
  }
}

struct ReadingEnvironmentTests {
  @Test @MainActor func earlyMaterialIsSharedByReadingAndTransactionRequests() async throws {
    let pages = AssemblyMaterialPages(holding: true)
    let fixture = try await AssemblyFixture.make(configuration: .production, pages: pages)
    defer { fixture.clean() }
    let owner = try fixture.currentOwner()
    let browser = try #require(fixture.service.browserProfile(for: owner))
    let requests = fixture.environment.core.requestAssembly
    var arrivals = pages.entered.stream.makeAsyncIterator()
    #expect(await arrivals.next() == owner)
    #expect(await pages.loads == [owner])
    #expect(fixture.environment.core.webClient === requests.webClient)
    let read = Task { try await requests.webClient.material(for: owner, profile: browser) }
    await pages.release()
    #expect(
      try await read.value.sessionUserID == owner.id.userID)
    // This synthetic home has no transaction chunk. Finding that out reuses its cached page.
    await #expect(throws: WebClientMaterialError.missingScript) {
      try await requests.transactions.refresh(owner: owner, profile: browser)
    }
    try await fixture.synchronize()
    #expect(await pages.loads == [owner])
    #expect(await pages.scriptLoads == 1)
  }

  @Test @MainActor func routineSelectionKeepsEachAccountsMaterialAndMaintenance() async throws {
    let pages = AssemblyMaterialPages()
    let fixture = try await AssemblyFixture.make(configuration: .production, pages: pages)
    defer { fixture.clean() }
    let requests = fixture.environment.core.requestAssembly
    let first = try fixture.currentOwner()
    let browser = try #require(fixture.service.browserProfile(for: first))
    var arrivals = pages.entered.stream.makeAsyncIterator()
    #expect(await arrivals.next() == first)
    _ = try await requests.webClient.material(for: first, profile: browser)
    try await fixture.service.select(AccountID(userID: "100102"))
    try await fixture.synchronize()
    let second = try fixture.currentOwner()
    #expect(await arrivals.next() == second)
    _ = try await requests.webClient.material(for: second, profile: browser)
    _ = try await requests.webClient.material(for: first, profile: browser)
    #expect(await pages.loads == [first, second])
    let passes = fixture.environment.core.scope.maintenancePasses
    let firstScope = try #require(fixture.environment.scope(ifPresentFor: first))
    try await fixture.service.select(first.id)
    try await fixture.synchronize()
    // A routine switch keeps the generation, the scope and the material of both accounts, and
    // the unchanged account set skips the journal and retention maintenance.
    #expect(try fixture.currentOwner() == first)
    #expect(fixture.environment.scope(ifPresentFor: first) === firstScope)
    #expect(fixture.environment.core.scope.maintenancePasses == passes)
    _ = try await requests.webClient.material(for: first, profile: browser)
    _ = try await requests.webClient.material(for: second, profile: browser)
    #expect(await pages.loads == [first, second])
    #expect(await pages.scriptLoads == 2)
  }

  @Test(arguments: [
    BackendMode.local, .synthetic,
  ])
  @MainActor func localAndSyntheticAssembliesDoNotPrewarm(mode: BackendMode)
    async throws
  {
    let pages = AssemblyMaterialPages()
    let configuration: ReadingConfiguration =
      mode == .local
      ? .local
      : ReadingConfiguration(backend: LocalServiceBackend())
    let fixture = try await AssemblyFixture.make(
      configuration: mode == .local ? configuration : nil, pages: pages)
    defer { fixture.clean() }
    try await fixture.synchronize()
    #expect(await pages.loads.isEmpty)
    #expect(await pages.scriptLoads == 0)
  }

  @Test @MainActor func failedAccountCacheRetentionCanRetryWithoutConstructingPublishing()
    async throws
  {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    #expect(fixture.environment.core.scope.swept)
    try await fixture.service.remove(AccountID(userID: "100102"))
    let directory = fixture.base.appendingPathComponent("cache/roost-timelines-v1")
    try FileManager.default.createDirectory(
      at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
    try Data([1]).write(to: directory)
    try await fixture.synchronize()
    #expect(!fixture.environment.core.scope.swept)
    #expect(fixture.events.publicationCount == 0)
    try FileManager.default.removeItem(at: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try await fixture.synchronize()
    #expect(fixture.environment.core.scope.swept)
    #expect(fixture.events.publicationCount == 0)
  }

  @Test(arguments: [false, true]) @MainActor
  func pollOpenedBeforeAccountSynchronizationRestoresItsDurableReceipt(confirmed: Bool) async throws
  {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let owner = try fixture.currentOwner()
    let target = PollVoteTarget(
      owner: owner, post: .init(postID: "SYNTHETIC-cold-poll"), cardURI: "card://SYNTHETIC-cold")
    // A previous process wrote the receipt. The new environment has not admitted its owners yet.
    let previous = PollVoteJournal(
      root: try! ApplicationSupportRoot.temporaryForTesting(
        fixture.base.appendingPathComponent("attachments")))
    try await previous.synchronize([owner])
    try await previous.claim(.init("choice2"), for: target)
    if confirmed { try await previous.confirm(.init("choice2"), for: target) }
    let model = fixture.environment.actions.pollVoting
    await model.load(target)
    #expect(model.states[target] == nil)
    try await fixture.synchronize()
    #expect(model.states[target] == (confirmed ? .confirmed("choice2") : .uncertain))
    #expect(try await previous.receipt(for: target)?.confirmed == confirmed)

    // A new account's first view can also precede the environment's synchronization task.
    try await AssemblyFixture.signIn(
      "100103", service: fixture.service, contexts: fixture.contexts)
    let otherOwner = try fixture.currentOwner()
    let other = PollVoteTarget(owner: otherOwner, post: target.post, cardURI: target.cardURI)
    await model.load(other)
    #expect(model.states[other] == nil)
    try await fixture.synchronize()
    #expect(model.states[other] == .ready)
    // Another account's login is a routine switch: the former session and its view state stay.
    #expect(model.states[target] == (confirmed ? .confirmed("choice2") : .uncertain))
    try await fixture.service.select(owner.id)
    let restored = PollVoteTarget(
      owner: try fixture.currentOwner(), post: target.post, cardURI: target.cardURI)
    await model.load(restored)
    try await fixture.synchronize()
    #expect(model.states[restored] == (confirmed ? .confirmed("choice2") : .uncertain))

    try await fixture.service.select(otherOwner.id)
    let currentOther = PollVoteTarget(
      owner: try fixture.currentOwner(), post: target.post, cardURI: target.cardURI)
    await model.load(currentOther)
    try await fixture.synchronize()
    #expect(model.states[currentOther] == .ready)

    try await fixture.service.remove(owner.id)
    try await fixture.synchronize()
    #expect(model.states[restored] == nil && model.states[currentOther] == .ready)
  }

  @Test @MainActor func pollJournalFailureStaysClosedUntilFreshSynchronization() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let owner = try fixture.currentOwner()
    let target = PollVoteTarget(
      owner: owner, post: .init(postID: "SYNTHETIC-waiting-poll"), cardURI: "card://SYNTHETIC")
    let model = fixture.environment.actions.pollVoting
    await model.load(target)
    let folder = fixture.base.appendingPathComponent("attachments/PollVotes")
    try FileManager.default.createDirectory(
      at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1]).write(to: folder)
    try await fixture.synchronize()
    #expect(model.states[target] == .unavailable)
    try FileManager.default.removeItem(at: folder)
    try await fixture.synchronize()
    #expect(model.states[target] == .ready)

    let corrupt = PollVoteTarget(
      owner: owner, post: .init(postID: "SYNTHETIC-corrupt-poll"), cardURI: target.cardURI)
    try await fixture.environment.core.pollVoteJournal.claim(.init("choice1"), for: corrupt)
    let files = try #require(
      FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
    let receipt = try #require((files.allObjects as? [URL])?.first { $0.pathExtension == "json" })
    try Data("corrupt".utf8).write(to: receipt)
    await model.load(corrupt)
    #expect(model.states[corrupt] == .unavailable)
    try await fixture.synchronize()
    #expect(model.states[corrupt] == .unavailable)
  }

  @Test @MainActor func startupSynchronizationAndSelectionDoNotConstructPublishing() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let environment = fixture.environment
    #expect(fixture.events.publicationCount == 0)
    #expect(environment.cachedPublishing == nil)
    #expect(environment.reading.preferences === environment.settings.preferences)
    try await fixture.synchronize()
    try await fixture.synchronize()
    try await fixture.service.select(AccountID(userID: "100102"))
    try await fixture.synchronize()
    #expect(fixture.events.publicationCount == 0)
    #expect(environment.cachedPublishing == nil)
    #expect(fixture.events.mediaSavingCount == 0)
    _ = environment.mediaSaving.saver
    _ = environment.mediaSaving.saver
    #expect(fixture.events.mediaSavingCount == 1)
    let first = environment.publishing
    #expect(fixture.events.publicationCount == 1)
    #expect(environment.cachedPublishing === first)
    let identities = await withTaskGroup(of: ObjectIdentifier.self) { group in
      for _ in 0..<8 {
        group.addTask { await MainActor.run { ObjectIdentifier(environment.publishing) } }
      }
      var ids: [ObjectIdentifier] = []
      for await id in group { ids.append(id) }
      return ids
    }
    #expect(identities.allSatisfy { $0 == ObjectIdentifier(first) })
    try await fixture.synchronize()
    #expect(environment.publishing === first)
    #expect(fixture.events.publicationCount == 1)
  }

  #if DEBUG
    @Test(arguments: ["text", "reply", "quote", "poll"]) @MainActor
    func firstUseAfterSelectionPublishesAndDeletesWithSharedSyntheticState(_ kind: String)
      async throws
    {
      let fixture = try await AssemblyFixture.make()
      defer { fixture.clean() }
      try await fixture.synchronize()
      try await fixture.service.select(AccountID(userID: "100102"))
      try await fixture.synchronize()
      let owner = try fixture.currentOwner()
      #expect(fixture.events.publicationCount == 0)
      let target: DraftTarget =
        kind == "reply"
        ? .reply(PostIdentity(postID: "800001"))
        : kind == "quote" ? .quote(PostIdentity(postID: "800001")) : .newPost
      let poll: DraftPoll? =
        kind == "poll"
        ? DraftPoll(
          choices: [.init(label: "A walk"), .init(label: "A book")], durationMinutes: 5) : nil
      let draft = try await fixture.environment.drafts.store.save(
        Draft(owner: owner.id, target: target, text: "A calm morning by the window.", poll: poll),
        owner: owner)
      let publishing = fixture.environment.publishing
      let post = try await publishing.coordinator.publish(draft, owner: owner)
      #expect(fixture.events.publicationCount == 1)
      #expect(try await fixture.environment.drafts.store.drafts(owner: owner).drafts.isEmpty)
      let reader = fixture.environment.reading.reader
      let binding = try await reader.open(
        slotID: UUID(),
        query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID), account: owner
      )
      #expect(try await reader.restore(binding) == .entityOnly)
      let immediate = try await TimelineProjector().project(reader.snapshot(binding))
      let firstPost = try #require(
        immediate.flatMap(\.children).compactMap { child -> PostRowModel? in
          if case .post(let value) = child.content, value.id == post { return value }
          return nil
        }.first)
      #expect(firstPost.available && firstPost.text == "A calm morning by the window.")
      if kind == "poll" {
        #expect(firstPost.card?.poll?.choices.map(\.label) == ["A walk", "A book"])
      }
      _ = try await reader.load(.refresh, binding: binding)
      let rows = try await TimelineProjector().project(reader.snapshot(binding))
      let posted = try #require(
        rows.flatMap(\.children).compactMap { child -> PostRowModel? in
          if case .post(let value) = child.content, value.id == post { return value }
          return nil
        }.first)
      try await fixture.environment.actions.deletion.delete(posted)
      await reader.close(binding)
      #expect(fixture.environment.actions.deletion.cacheWriteFailures.isEmpty)
      #expect(fixture.environment.publishing === publishing)
    }
  #endif

  @Test @MainActor func replacedSessionCancelsExistingUploadWithoutCreatingOrRebuildingPublisher()
    async throws
  {
    let upload = AssemblyUploadGate()
    let publisher = AssemblyPublisher()
    let fixture = try await AssemblyFixture.make { core in
      let coordinator = PublishCoordinator(
        drafts: core.draftStore, attachments: core.attachmentStore,
        uploader: MediaUploader(
          commands: upload, policy: core.uploadWait,
          scratch: core.root.appendingPathComponent("test-upload")),
        publisher: publisher, category: { _, _ in "tweet_image" },
        photoPreparationDirectory: core.root.appendingPathComponent("prepared"))
      return PublishingServices(
        coordinator: coordinator,
        threads: ThreadPublishCoordinator(
          threads: core.threadDraftStore, drafts: core.draftStore,
          publishing: coordinator, verifier: AssemblyVerifier()), community: nil)
    }
    defer { fixture.clean() }
    try await fixture.synchronize()
    let owner = try fixture.currentOwner()
    let source = fixture.base.appendingPathComponent("pixel.png")
    let png = try #require(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
      ))
    try png.write(to: source)
    let attachment = try fixture.environment.drafts.attachments.importFile(
      from: source, owner: owner, contentType: "image/png")
    let draft = try await fixture.environment.drafts.store.save(
      Draft(owner: owner.id, target: .newPost, text: "A small photo.", attachments: [attachment]),
      owner: owner)
    let publishing = fixture.environment.publishing
    let updates = await publishing.coordinator.updates(owner: owner)
    _ = try await publishing.coordinator.start(draft, owner: owner)
    let coordinator = publishing.coordinator
    let began = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for await _ in upload.entered.stream { return true }
        return false
      }
      group.addTask {
        let stream = await coordinator.updates(owner: owner)
        for await tasks in stream {
          if let task = tasks.first(where: { $0.id == draft.id }), !task.phase.isRunning {
            return false
          }
        }
        return false
      }
      let entered = await group.next() ?? false
      group.cancelAll()
      return entered
    }
    guard began else { throw AssemblyTestError.unexpected }
    try await AssemblyFixture.signIn(
      owner.id.userID, service: fixture.service,
      contexts: fixture.contexts, target: owner.id)
    try await fixture.synchronize()
    #expect(try fixture.currentOwner() != owner)
    #expect(fixture.environment.publishing === publishing)
    await upload.release()
    var terminal: PublishTaskPhase?
    for await tasks in updates {
      if let task = tasks.first(where: { $0.id == draft.id }), !task.phase.isRunning {
        terminal = task.phase
        break
      }
    }
    #expect(terminal == .cancelled)
    #expect(await publisher.creates == 0)
  }

  @Test @MainActor func settingsStorageDoesNotRetainTheCompositionRoot() async throws {
    var fixture: AssemblyFixture? = try await AssemblyFixture.make()
    let base = try #require(fixture?.base)
    defer {
      try? FileManager.default.removeItem(at: base)
    }
    let storage = try #require(fixture?.environment.settings.storage)
    weak var root: ReadingEnvironment?
    root = fixture?.environment
    fixture = nil
    #expect(root == nil)
    _ = storage
  }

  @Test @MainActor func profileEditJournalSurvivesCacheDirectoryCleanup() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let owner = try fixture.currentOwner()
    let operation = UUID()
    let fields = OwnProfileFields(
      name: "Roost Reader", bio: "Durable profile edit receipt", location: "", website: "")
    let receipt = try await fixture.environment.core.profileEditJournal.claim(
      fields, operation: operation, owner: owner)
    let cacheRoot = fixture.base.appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    try FileManager.default.removeItem(at: cacheRoot)
    try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.base.appendingPathComponent("attachments/ProfileEditing").path))
    #expect(try await fixture.environment.core.profileEditJournal.receipt(owner: owner) == receipt)
  }

  @Test @MainActor func listDeletionJournalFailureDoesNotBlockSiblingJournalsOrSameRevisionRetry()
    async throws
  {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let owner = try fixture.currentOwner()
    let listDeletionPath = fixture.base.appendingPathComponent("attachments/ListDeletion")
    try FileManager.default.createDirectory(
      at: listDeletionPath.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1]).write(to: listDeletionPath)
    try await fixture.synchronize()
    // Sibling journals (banner, muted keywords, profile edits) still synchronized cleanly.
    #expect(try await fixture.environment.core.profileEditJournal.receipt(owner: owner) == nil)
    #expect(fixture.environment.core.scope.failedSteps.contains("listDeletionJournal"))
    #expect(!fixture.environment.core.scope.failedSteps.contains("mutedKeywordJournal"))
    #expect(!fixture.environment.core.scope.failedSteps.contains("listBannerJournal"))
    // Fixing the failure allows same-revision retry to clear the failed step.
    try FileManager.default.removeItem(at: listDeletionPath)
    try await fixture.synchronize()
    #expect(fixture.environment.core.scope.failedSteps.isEmpty)
  }

  @Test @MainActor func accountRemovalDeletesDraftsAndLocalAttachmentsOnlyForRemovedAccount()
    async throws
  {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let first = try fixture.currentOwner()
    let source = fixture.base.appendingPathComponent("sample.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
    let firstAttachment = try fixture.environment.drafts.attachments.importFile(
      from: source, owner: first, contentType: "image/png")
    _ = try await fixture.environment.drafts.store.save(
      Draft(owner: first.id, target: .newPost, text: "removed", attachments: [firstAttachment]),
      owner: first)
    try await fixture.service.select(AccountID(userID: "100102"))
    try await fixture.synchronize()
    let second = try fixture.currentOwner()
    let secondAttachment = try fixture.environment.drafts.attachments.importFile(
      from: source, owner: second, contentType: "image/png")
    _ = try await fixture.environment.drafts.store.save(
      Draft(owner: second.id, target: .newPost, text: "kept", attachments: [secondAttachment]),
      owner: second)

    try await fixture.service.remove(first.id)
    // Authoritative removal deletes drafts and local attachments BEFORE remove(_:) returns,
    // without waiting for ReadingEnvironment.synchronize(_:).
    #expect(
      (try? fixture.environment.drafts.attachments.url(for: firstAttachment, owner: first.id))
        == nil)
    #expect(
      (try? fixture.environment.drafts.attachments.url(for: secondAttachment, owner: second.id))
        != nil)
    #expect(try await fixture.environment.drafts.store.drafts(owner: second).drafts.count == 1)

    // Even if the same account ID re-logs in immediately before ReadingEnvironment receives
    // the intermediate snapshot (simulating `.bufferingNewest(1)` coalescing), old drafts &
    // attachments stay gone and `confirmedRemovals` triggers cache purge on the coalesced sync.
    try await AssemblyFixture.signIn(
      first.id.userID, service: fixture.service, contexts: fixture.contexts)
    try await fixture.synchronize()
    let relogged = try fixture.currentOwner()
    #expect(relogged.id == first.id)
    #expect(try await fixture.environment.drafts.store.drafts(owner: relogged).drafts.isEmpty)
    #expect(
      (try? fixture.environment.drafts.attachments.url(for: firstAttachment, owner: first.id))
        == nil)
    #expect(fixture.environment.core.scope.processedRemovals[first.id] != nil)
  }

  @Test @MainActor
  func complementSweepNeverDeletesDraftsOrAttachmentsForOmittedAccount() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let first = try fixture.currentOwner()
    let source = fixture.base.appendingPathComponent("orphan.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
    let attachment = try fixture.environment.drafts.attachments.importFile(
      from: source, owner: first, contentType: "image/png")
    _ = try await fixture.environment.drafts.store.save(
      Draft(owner: first.id, target: .newPost, text: "keep-me", attachments: [attachment]),
      owner: first)

    // Synchronizing a snapshot that omits `first` (as happens when a corrupt registry row
    // cannot recover its AccountID) must NEVER complement-sweep drafts or local attachments.
    let current = try #require(fixture.service.current)
    let omitted = SessionSnapshot(
      revision: current.revision + 1,
      initialized: true,
      accounts: current.accounts.filter { $0.id != first.id },
      activeAccount: AccountID(userID: "100102"),
      logins: [])
    await fixture.environment.synchronize(omitted)
    #expect(
      (try? fixture.environment.drafts.attachments.url(for: attachment, owner: first.id)) != nil)
    #expect(try await fixture.environment.drafts.store.drafts(owner: first).drafts.count == 1)
  }

  @Test @MainActor
  func failedAttachmentRemovalStaysPendingAndCompletesOnNextLaunch() async throws {
    final class FlakyAttachments: AttachmentStoring {
      let base: AttachmentStore
      let shouldFailRemoval = Mutex(true)
      init(_ base: AttachmentStore) { self.base = base }
      func importFile(from source: URL, owner: AccountID, contentType: String?) throws
        -> DraftAttachment
      { try base.importFile(from: source, owner: owner, contentType: contentType) }
      func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
        try base.url(for: attachment, owner: owner)
      }
      func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws {
        try base.removeIfPresent(attachment, owner: owner)
      }
      func remove(_ attachment: DraftAttachment, owner: AccountID) throws {
        try base.remove(attachment, owner: owner)
      }
      func removeAccount(_ owner: AccountID) throws {
        let fail = shouldFailRemoval.withLock { $0 }
        if fail { throw AttachmentError.storageFailed }
        try base.removeAccount(owner)
      }
    }
    let persistence = try await PersistenceActor.open(inMemory: true)
    let pointerStorage = InMemoryAccountPointerStorage()
    let base = URL.temporaryDirectory.appendingPathComponent("Roost-flaky-\(UUID())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: base)
    }
    let attachmentsDir = base.appendingPathComponent("attachments")
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(attachmentsDir)
    let realAttachments = AttachmentStore(root: attachmentsDir)
    let flaky = FlakyAttachments(realAttachments)
    let durableReceipts = DurableAccountReceipts(root: dataRoot)
    let secrets = AssemblySecrets()
    let contexts = AssemblyWebContexts()
    let service = AccountService(
      persistence: persistence, vault: CredentialVault(store: secrets),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: false, attachments: flaky, durableReceipts: durableReceipts)
    try await service.start()
    try await AssemblyFixture.signIn("100101", service: service, contexts: contexts)
    let owner = try #require(service.current?.accounts.first?.reference)
    let source = base.appendingPathComponent("f.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
    let attachment = try realAttachments.importFile(
      from: source, owner: owner.id, contentType: "image/png")
    let draftStore = DraftStore(persistence: persistence)
    _ = try await draftStore.save(
      Draft(owner: owner.id, target: .newPost, text: "pending", attachments: [attachment]),
      owner: owner)

    // Attachment deletion fails -> removal throws, account stays quarantined, draft not deleted yet.
    await #expect(throws: (any Error).self) { try await service.remove(owner.id) }
    #expect(service.current?.accounts.first?.diagnostic == .cleanupFailed)
    #expect((try? realAttachments.url(for: attachment, owner: owner.id)) != nil)

    // Next launch retries pending removal and cleans up both drafts and attachments.
    flaky.shouldFailRemoval.withLock { $0 = false }
    let restarted = AccountService(
      persistence: persistence, vault: CredentialVault(store: secrets),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: false, attachments: flaky, durableReceipts: durableReceipts)
    try await restarted.start()
    #expect(restarted.current?.accounts.isEmpty == true)
    #expect(restarted.current?.confirmedRemovals[owner.id] != nil)
    #expect((try? realAttachments.url(for: attachment, owner: owner.id)) == nil)
    // Re-signing in with the same ID confirms the old draft rows were deleted on removal.
    try await AssemblyFixture.signIn("100101", service: restarted, contexts: contexts)
    let relogged = try #require(restarted.current?.accounts.first?.reference)
    #expect(try await draftStore.drafts(owner: relogged).drafts.isEmpty)
  }

  @Test @MainActor func publicReadingEnvironmentRejectsTemporaryAttachmentsRoot() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let tempAttachments = FileManager.default.temporaryDirectory.appendingPathComponent(
      "Roost-temp-root-\(UUID())", isDirectory: true)
    #expect(throws: ApplicationSupportRootError.temporaryDirectoryForbidden) {
      _ = try ReadingEnvironment(
        persistence: fixture.persistence, service: fixture.service,
        root: fixture.base.appendingPathComponent("cache2"),
        preferences: fixture.environment.settings.preferences,
        attachmentsRoot: tempAttachments)
    }
  }

  @Test @MainActor
  func accountScopeSupportsMultiActivePostWindowsAndInvalidatesOnRemoval() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let scopeA = fixture.environment.scope(for: accountA)
    #expect(scopeA.owner == accountA)
    #expect(!scopeA.isInvalidated)

    // Register Account A in a secondary iPad post window, then switch the main window to Account B.
    let postWindowScene = UUID()
    await fixture.service.registerWindowAccount(accountA.id, sceneID: postWindowScene)
    try await fixture.service.select(AccountID(userID: "100102"))
    try await fixture.synchronize()

    let accountB = try fixture.currentOwner()
    #expect(accountB.id == AccountID(userID: "100102"))
    let scopeB = fixture.environment.scope(for: accountB)
    #expect(scopeB.owner == accountB)
    #expect(scopeA !== scopeB)

    // Account A's scope stays alive and unchanged, and both A and B pass image access simultaneously.
    #expect(fixture.environment.scope(for: accountA) === scopeA)
    #expect(!scopeA.isInvalidated)
    try await fixture.service.validateImageAccess(accountA)
    try await fixture.service.validateImageAccess(accountB)
    #expect(fixture.environment.activeScope === scopeB)

    // Closing the post window and removing Account A invalidates Account A's scope while B stays active.
    await fixture.service.unregisterWindowAccount(sceneID: postWindowScene)
    try await fixture.service.remove(accountA.id)
    try await fixture.synchronize()
    #expect(scopeA.isInvalidated)
    #expect(!scopeB.isInvalidated)
    #expect(fixture.environment.activeScope === scopeB)
  }

  @Test @MainActor
  func switchingAccountsABARetainsReadingAnchorAndIsolatesScopes() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let queryA = QueryIdentity(account: accountA.id, timeline: .home)
    let reader = fixture.environment.reading.reader
    let slotA = try await reader.open(slotID: UUID(), query: queryA, account: accountA)
    _ = try await reader.load(.refresh, binding: slotA)
    let firstRows = try await TimelineProjector().project(reader.snapshot(slotA))
    #expect(!firstRows.isEmpty)
    await reader.close(slotA)

    // Switch A -> B -> A.
    try await fixture.service.select(AccountID(userID: "100102"))
    try await fixture.synchronize()
    let accountB = try fixture.currentOwner()
    #expect(fixture.environment.activeScope?.owner == accountB)

    try await fixture.service.select(accountA.id)
    try await fixture.synchronize()
    let restoredA = try fixture.currentOwner()
    #expect(fixture.environment.activeScope?.owner == restoredA)

    // Restoring A's timeline recovers its saved entries without leaking B's data.
    let reopened = try await reader.open(slotID: UUID(), query: queryA, account: restoredA)
    _ = try await reader.restore(reopened)
    let restoredRows = try await TimelineProjector().project(reader.snapshot(reopened))
    #expect(!restoredRows.isEmpty)
    #expect(restoredRows.first?.id == firstRows.first?.id)
    await reader.close(reopened)
  }

  @Test @MainActor
  func listFollowModelDoesNotSetFailedOnCancellationOrOwnershipError() async throws {
    struct ThrowingListFollower: ListFollowChanging {
      let error: any Error
      func setFollowing(_ desired: Bool, list: String, owner: AccountRef) async throws {
        throw error
      }
    }
    let owner = AccountRef(id: AccountID(userID: "100101"), sessionGeneration: 1)
    let list = ListSummary(
      id: "list-1", name: "Reading", description: nil, isPrivate: false, memberCount: 5,
      ownerUsername: nil, subscriberCount: 1, following: false, ownerID: "999999")
    for ignored in [CancellationError() as any Error, OwnershipError.superseded] {
      let model = ListFollowModel(changer: ThrowingListFollower(error: ignored), owner: owner)
      let ok = await model.setFollowing(true, list: list, owner: owner, readStartedAt: .now)
      #expect(!ok)
      #expect(!model.failed)
    }
  }

  /// Guards D2: synchronize must never block on remote sensitive-media reads.
  @Test @MainActor
  func synchronizeDoesNotBlockOnBlockedSensitiveMediaRead() async throws {
    actor HungSensitiveMedia: SensitiveMediaSettingsChanging {
      private var continuation: CheckedContinuation<SensitiveMediaSettings, any Error>?
      func read(owner: AccountRef) async throws -> SensitiveMediaSettings {
        try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { continuation = $0 }
        } onCancel: {
          Task { await self.cancel() }
        }
      }
      func change(_ enabled: Bool, owner: AccountRef) async -> PostActionResult<
        SensitiveMediaSettings
      > {
        PostActionResult(outcome: .notSent(.unavailable), dispatched: false)
      }
      func cancel() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
      }
    }
    @MainActor struct HungSensitiveBackend: ServiceBackend {
      let base = LiveServiceBackend()
      let hung: HungSensitiveMedia
      var mode: BackendMode { base.mode }
      var capabilities: ServiceCapabilities { base.capabilities }
      var prewarmsLiveSession: Bool { false }
      func makeCoreAdapters(context: ServiceBackendContext) -> CoreBackendAdapters {
        CoreBackendAdapters(sensitiveMedia: hung)
      }
      func makeTimelineAdapters(context: ServiceBackendContext) -> TimelineBackendAdapters {
        base.makeTimelineAdapters(context: context)
      }
      func makeReadingAdapters(
        context: ServiceBackendContext, reader: TimelineReader
      ) -> ReadingBackendAdapters {
        base.makeReadingAdapters(context: context, reader: reader)
      }
      func makeActionAdapters(
        context: ServiceBackendContext, reader: TimelineReader
      ) -> ActionBackendAdapters {
        base.makeActionAdapters(context: context, reader: reader)
      }
      func makeCollectionAdapters(context: ServiceBackendContext) -> CollectionBackendAdapters {
        base.makeCollectionAdapters(context: context)
      }
      func makeSettingsAdapters(context: ServiceBackendContext) -> SettingsBackendAdapters {
        base.makeSettingsAdapters(context: context)
      }
      func makePublishingAdapters(
        context: ServiceBackendContext,
        quoteAddress: @escaping @Sendable (PostIdentity, AccountRef) async -> URL?
      ) -> PublishingBackendAdapters {
        base.makePublishingAdapters(context: context, quoteAddress: quoteAddress)
      }
      func makeMediaSavingAdapters(context: ServiceBackendContext) -> MediaSavingBackendAdapters {
        base.makeMediaSavingAdapters(context: context)
      }
    }
    let hung = HungSensitiveMedia()
    let config = ReadingConfiguration(backend: HungSensitiveBackend(hung: hung))
    let fixture = try await AssemblyFixture.make(configuration: config)
    defer {
      Task { await hung.cancel() }
      fixture.clean()
    }
    // Synchronize returns promptly even though `hung.read` never resolves.
    try await fixture.synchronize()
    let owner = try fixture.currentOwner()
    #expect(fixture.environment.scope(ifPresentFor: owner) != nil)
    await hung.cancel()
  }

  /// Guards D3 (Q8-2): per-account preferences load independently across concurrent windows,
  /// device preferences stay live across scopes, and registering a post window after switching
  /// aligns CookieJar session generation so image credentials succeed.
  @Test @MainActor
  func multiWindowPreferencesIsolatePerAccountAndSyncCookieJarGeneration() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let scopeA0 = try #require(fixture.environment.scope(ifPresentFor: accountA))
    while scopeA0.reading.preferences.accountState == .loading { await Task.yield() }
    scopeA0.reading.preferences.set(.replySort, value: ReplySort.recent.rawValue, owner: accountA)
    await scopeA0.reading.preferences.flush()

    // Switch main window to B while A has no post window; A keeps its session generation.
    try await fixture.service.select(AccountID(userID: "100102"))
    try await fixture.synchronize()
    let accountB = try fixture.currentOwner()
    let scopeB = try #require(fixture.environment.scope(ifPresentFor: accountB))
    while scopeB.reading.preferences.accountState == .loading { await Task.yield() }
    scopeB.reading.preferences.set(.replySort, value: ReplySort.likes.rawValue, owner: accountB)
    await scopeB.reading.preferences.flush()

    // Now open a post window for A while main window remains on B.
    let postScene = UUID()
    await fixture.service.registerWindowAccount(accountA.id, sceneID: postScene)
    try await fixture.synchronize()
    let renewedA = try #require(
      fixture.service.current?.accounts.first { $0.id == accountA.id }?.reference)
    #expect(renewedA == accountA)

    // CookieJar generation matches for A's post window.
    let requestA = try await fixture.service.beginRequest(owner: renewedA)
    #expect(requestA.lease.credential.account == renewedA)
    await fixture.service.finishRequest(requestA)
    try await fixture.service.validateImageAccess(renewedA)

    // A's scope loads A's replySort independently while B's scope keeps B's replySort.
    let scopeA = try #require(fixture.environment.scope(ifPresentFor: renewedA))
    while scopeA.reading.preferences.accountState == .loading { await Task.yield() }
    #expect(scopeA.reading.preferences.account == renewedA)
    #expect(scopeA.reading.preferences.accountState == .ready)
    #expect(scopeA.reading.preferences.replySort(for: renewedA) == .recent)
    #expect(scopeB.reading.preferences.replySort(for: accountB) == .likes)

    // Device preference updates propagate live across both scopes via shared deviceOwner.
    scopeA.settings.preferences.set(.appearance, value: AppAppearance.dark.rawValue)
    await scopeA.settings.preferences.flush()
    #expect(scopeA.settings.preferences.appearance == .dark)
    #expect(scopeB.settings.preferences.appearance == .dark)
    #expect(fixture.environment.settings.preferences.appearance == .dark)

    await fixture.service.unregisterWindowAccount(sceneID: postScene)
  }

  /// Guards F5: switching main window A -> B -> A while a secondary window keeps A alive
  /// increments `chatLockEpochs[A]` so even a coalesced snapshot immediately locks A's chat UI,
  /// coordinator memory, and crypto keyring.
  @Test @MainActor
  func coalescedMainWindowSwitchStillLocksChatMemoryAndKeyring() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let accountBID = AccountID(userID: "100102")
    let postScene = UUID()

    // Keep A open in a secondary post window so A -> B -> A does not rotate A's generation.
    await fixture.service.registerWindowAccount(accountA.id, sceneID: postScene)
    try await fixture.synchronize()
    let scopeA = try #require(fixture.environment.scope(ifPresentFor: accountA))
    #expect(await scopeA.reading.chat.submitPIN(SyntheticChat.defaultPIN, rememberOnDevice: false))
    #expect(scopeA.reading.chat.keyringState != .locked)
    #expect(!scopeA.reading.chat.conversations.isEmpty)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) != .locked)

    // Perform A -> B -> A BEFORE feeding any intermediate snapshot to ReadingEnvironment,
    // simulating `.bufferingNewest(1)` coalescing B while maintenance is busy.
    try await fixture.service.select(accountBID)
    try await fixture.service.select(accountA.id)
    let coalesced = try #require(fixture.service.current)
    #expect(coalesced.activeAccount == accountA.id)
    #expect((coalesced.chatLockEpochs[accountA.id] ?? 0) >= 1)

    await fixture.environment.synchronize(coalesced)
    #expect(scopeA.reading.chat.keyringState == .locked)
    #expect(scopeA.reading.chat.conversations.isEmpty)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) == .locked)
    await fixture.service.unregisterWindowAccount(sceneID: postScene)
  }

  /// Guards F8: an invalidated older `ChatModel` whose delayed `unlock` throws `invalidPIN`
  /// must neither clear a newer session's saved PIN nor enqueue/send messages.
  @Test @MainActor
  func invalidatedChatModelCannotClearNewerSessionsSavedPIN() async throws {
    actor GatedUnlockCrypto: ChatCryptoBridging, ChatServing, ChatTokenProviding {
      let enteredOld = AsyncStream<Void>.makeStream()
      private var oldContinuation: CheckedContinuation<Void, Never>?
      private var oldReleased = false
      var sendCount = 0

      func releaseOld() {
        oldReleased = true
        oldContinuation?.resume()
        oldContinuation = nil
      }

      func keyringVersions(for owner: AccountRef) async throws -> [ChatKeyPairStatus] {
        [ChatKeyPairStatus(version: 1, isHealthy: true)]
      }

      func unlock(pin: String, owner: AccountRef) async throws -> [ChatKeyPairStatus] {
        if owner.sessionGeneration == 1 {
          enteredOld.continuation.yield(())
          if !oldReleased {
            await withCheckedContinuation { oldContinuation = $0 }
          }
          throw ChatError.invalidPIN
        }
        guard pin == "246810" else { throw ChatError.invalidPIN }
        return [ChatKeyPairStatus(version: 1, isHealthy: true)]
      }

      func recoverCorruptedLatestKey(pin: String, owner: AccountRef) async throws
        -> [ChatKeyPairStatus]
      {
        try await unlock(pin: pin, owner: owner)
      }

      func verifyAndDecode(_ event: ChatWireEvent, owner: AccountRef) async
        -> ChatEventVerification
      {
        .unknown
      }

      func lock(account: AccountID?) async {}
      func conversations(token: CredentialRef, owner: AccountRef) async throws -> [ChatConversation]
      { [] }
      func requestsPage(cursor: String?, token: CredentialRef, owner: AccountRef) async throws
        -> ChatRequestsPage
      { ChatRequestsPage(items: [], nextCursor: nil) }
      func mutateRequest(
        _ id: String, decision: ChatRequestDecision, token: CredentialRef, owner: AccountRef
      ) async throws -> ChatConversation? { nil }
      func messages(
        conversationID: String, token: CredentialRef, owner: AccountRef
      ) async throws -> [ChatMessage] { [] }
      func openDirectConversation(
        with user: UserIdentity, token: CredentialRef, owner: AccountRef
      ) async throws -> ChatConversation { throw ChatError.unavailable }
      func sendMessage(
        _ item: ChatOutboxItem, token: CredentialRef, owner: AccountRef
      ) async throws -> ChatMessage {
        sendCount += 1
        throw ChatError.unavailable
      }
      func currentChatToken(for owner: AccountRef) async throws -> CredentialRef {
        CredentialRef(account: owner, audience: .xchat, mode: .bearerToken, revision: 1)
      }
      func refreshChatToken(for owner: AccountRef) async throws -> CredentialRef {
        CredentialRef(account: owner, audience: .xchat, mode: .bearerToken, revision: 2)
      }
    }

    let dir = URL.temporaryDirectory.appendingPathComponent("Roost-chat-pin-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(dir)
    let outbox = ChatOutboxJournal(root: dataRoot)
    let backend = GatedUnlockCrypto()
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: outbox)
    let pinStore = ChatPINStore(store: AssemblySecrets())
    let account = AccountID(userID: "100101")
    let gen1 = AccountRef(id: account, sessionGeneration: 1)
    let gen2 = AccountRef(id: account, sessionGeneration: 2)
    try await coordinator.synchronize([gen1])
    try await pinStore.save("111111", for: account)

    let oldModel = ChatModel(coordinator: coordinator, pinStore: pinStore, owner: gen1)
    let oldTask = Task { _ = await oldModel.submitPIN("111111") }
    var waitOld = backend.enteredOld.stream.makeAsyncIterator()
    _ = await waitOld.next()

    // Session rotates: oldModel is invalidated and gen2 saves the valid PIN "246810".
    oldModel.invalidate()
    try await coordinator.synchronize([gen2])
    let newModel = ChatModel(coordinator: coordinator, pinStore: pinStore, owner: gen2)
    #expect(await newModel.submitPIN("246810", rememberOnDevice: true))
    #expect(try await pinStore.read(account) == "246810")

    // Old model's delayed invalidPIN returns; gen2's saved PIN MUST remain intact.
    await backend.releaseOld()
    await oldTask.value
    #expect(try await pinStore.read(account) == "246810")

    // Conditional clear with stale PIN also preserves the newer PIN directly.
    try await pinStore.clear(account, ifMatching: "111111")
    #expect(try await pinStore.read(account) == "246810")

    // Invalidated old model cannot enqueue or send messages.
    await oldModel.sendMessage(text: "stale", in: "conv-1")
    #expect(try await outbox.items(for: gen2).isEmpty)
    #expect(await backend.sendCount == 0)
  }

  /// Guards F7: pending list-banner file cleanup is deferred out of `ReadingEnvironment.init`
  /// until post-ready maintenance so cold launch never blocks on banner receipt disk sweeps.
  @Test @MainActor func listBannerPendingCleanupDefersUntilPostReadyMaintenance() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let owner = try fixture.currentOwner()
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(
      fixture.base.appendingPathComponent("attachments"))
    let journal = ListBannerFileJournal(root: dataRoot)
    let pendingID = try journal.begin(owner: owner)
    #expect(try journal.pendingIDs() == [pendingID])

    // Reconstruct ReadingEnvironment: init must NOT synchronously sweep pending banner files.
    await fixture.environment.core.cache.close()
    let reopened = try ReadingEnvironment(
      persistence: fixture.persistence, service: fixture.service,
      root: fixture.base.appendingPathComponent("cache"),
      preferences: fixture.environment.settings.preferences,
      options: ReadingAssemblyOptions(
        attachmentsRoot: dataRoot.url, dataRoot: dataRoot,
        mediaSaveDirectory: fixture.base.appendingPathComponent("saves"),
        sharedAttachmentStore: fixture.environment.core.attachmentStore))
    #expect(try journal.pendingIDs() == [pendingID])

    // Post-ready maintenance runs the pending cleanup off the main actor and clears the orphan entry.
    await reopened.retryPendingListBannerCleanupIfNeeded()
    #expect(try journal.pendingIDs().isEmpty)
    #expect(reopened.core.didRetryListBannerCleanup)

    // R9: If a pending banner cleanup fails (corrupt receipt), `didRetryListBannerCleanup` stays
    // false so a subsequent maintenance pass retries and succeeds once the fault clears.
    let badID = try journal.begin(owner: owner)
    let digest = try Data.sortedJSON(owner.id).sha256Hex
    let receiptPath = dataRoot.url.appendingPathComponent(
      "ListBannerPreparation/receipts/\(digest)/\(badID.uuidString).json")
    let originalReceipt = try Data(contentsOf: receiptPath)
    try Data("{bad".utf8).write(to: receiptPath)
    let reopenedWithFault = try ReadingEnvironment(
      persistence: fixture.persistence, service: fixture.service,
      root: fixture.base.appendingPathComponent("cache-fault"),
      preferences: fixture.environment.settings.preferences,
      options: ReadingAssemblyOptions(
        attachmentsRoot: dataRoot.url, dataRoot: dataRoot,
        mediaSaveDirectory: fixture.base.appendingPathComponent("saves"),
        sharedAttachmentStore: fixture.environment.core.attachmentStore))
    await reopenedWithFault.retryPendingListBannerCleanupIfNeeded()
    #expect(reopenedWithFault.core.listBannerCleanupFailed)
    #expect(!reopenedWithFault.core.didRetryListBannerCleanup)

    // Restore valid receipt and retry: succeeds and clears failure flag.
    try originalReceipt.write(to: receiptPath)
    await reopenedWithFault.retryPendingListBannerCleanupIfNeeded()
    #expect(!reopenedWithFault.core.listBannerCleanupFailed)
    #expect(reopenedWithFault.core.didRetryListBannerCleanup)
    #expect(try journal.pendingIDs().isEmpty)
  }

  /// Guards R4: switching the main window A -> B while a secondary window keeps A alive locks A's
  /// chat UI, coordinator cache, and crypto keyring BEFORE `AccountService.select(B)` returns —
  /// even when asynchronous `synchronize` maintenance has not run yet.
  @Test @MainActor
  func firstMainWindowSwitchLocksChatImmediatelyBeforeSynchronizeRuns() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let accountBID = AccountID(userID: "100102")
    let postScene = UUID()

    await fixture.service.registerWindowAccount(accountA.id, sceneID: postScene)
    try await fixture.synchronize()
    let scopeA = try #require(fixture.environment.scope(ifPresentFor: accountA))
    #expect(await scopeA.reading.chat.submitPIN(SyntheticChat.defaultPIN, rememberOnDevice: false))
    #expect(scopeA.reading.chat.keyringState != .locked)
    #expect(!scopeA.reading.chat.conversations.isEmpty)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) != .locked)

    // Perform ONLY the first A -> B switch and do NOT call fixture.synchronize() yet (simulating
    // slow maintenance blocking the snapshot stream). A must ALREADY be locked upon return.
    try await fixture.service.select(accountBID)
    #expect(scopeA.reading.chat.keyringState == .locked)
    #expect(scopeA.reading.chat.conversations.isEmpty)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) == .locked)

    // Switching B -> A without re-entering PIN must keep A locked.
    try await fixture.service.select(accountA.id)
    try await fixture.synchronize()
    #expect(scopeA.reading.chat.keyringState == .locked)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) == .locked)
    await fixture.service.unregisterWindowAccount(sceneID: postScene)
  }

  /// Guards R9: transient WebKit store removal failures leave `sweepOrphanWebContextsIfNeeded()`
  /// retriable so a subsequent pass removes the orphaned store instead of permanently dropping it.
  @Test @MainActor
  func orphanWebContextSweepRemainsRetriableAfterTransientFailure() async throws {
    @MainActor final class FlakyWebContexts: WebContextStore {
      private var ids: Set<UUID> = []
      var failRemoval = true
      func add(_ id: UUID) { ids.insert(id) }
      func identifiers() async -> [UUID] { Array(ids) }
      func remove(_ id: UUID) async throws {
        if failRemoval { throw AttachmentError.storageFailed }
        ids.remove(id)
      }
    }

    let persistence = try await PersistenceActor.open(inMemory: true)
    let base = URL.temporaryDirectory.appendingPathComponent("Roost-r9-\(UUID())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: base)
    }
    let contexts = FlakyWebContexts()
    let orphanID = UUID()
    contexts.add(orphanID)
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("attachments"))
    let service = AccountService(
      persistence: persistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(), webContexts: contexts,
      ownsAllWebContexts: true, attachments: AttachmentStore(root: dataRoot.url),
      durableReceipts: DurableAccountReceipts(root: dataRoot))
    try await service.start()

    // First sweep hits transient failure: orphan remains and sweep flag stays pending.
    await service.sweepOrphanWebContextsIfNeeded()
    #expect(await contexts.identifiers().contains(orphanID))

    // Once transient error clears, retrying removes the orphaned WebKit store.
    contexts.failRemoval = false
    await service.sweepOrphanWebContextsIfNeeded()
    #expect(await contexts.identifiers().isEmpty)
  }

  /// Guards R4 P1: signing in a new account via `AccountService.completeLogin` switches the main
  /// window away from A and MUST immediately lock A's secondary-window chat UI and coordinator
  /// memory BEFORE `completeLogin` returns, even when maintenance `synchronize` has not run yet.
  @Test @MainActor
  func completeLoginSwitchingMainAccountLocksPreviousChatImmediately() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let postScene = UUID()

    await fixture.service.registerWindowAccount(accountA.id, sceneID: postScene)
    try await fixture.synchronize()
    let scopeA = try #require(fixture.environment.scope(ifPresentFor: accountA))
    #expect(await scopeA.reading.chat.submitPIN(SyntheticChat.defaultPIN, rememberOnDevice: false))
    #expect(scopeA.reading.chat.keyringState != .locked)
    #expect(!scopeA.reading.chat.conversations.isEmpty)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) != .locked)

    // Sign in a 3rd account C via real `AccountService.completeLogin` WITHOUT running `synchronize`.
    try await AssemblyFixture.signIn("100103", service: fixture.service, contexts: fixture.contexts)
    #expect(fixture.service.current?.activeAccount == AccountID(userID: "100103"))
    #expect(scopeA.reading.chat.keyringState == .locked)
    #expect(scopeA.reading.chat.conversations.isEmpty)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) == .locked)
    await fixture.service.unregisterWindowAccount(sceneID: postScene)
  }

  /// Guards R2 P2: public `ReadingEnvironment` convenience init reuses `AccountService`'s shared
  /// gated `AttachmentStore` and `DurableAccountReceipts` so sync, import, removal, and re-login
  /// all operate on the single authoritative gate.
  @Test @MainActor
  func publicReadingEnvironmentInitReusesAccountServiceSharedStores() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let owner = try fixture.currentOwner()
    let pubEnv = try ReadingEnvironment(
      persistence: fixture.persistence, service: fixture.service,
      root: fixture.base.appendingPathComponent("pub-cache"),
      preferences: fixture.environment.settings.preferences,
      attachmentsRoot: nil)
    let file = fixture.base.appendingPathComponent("pub-attach.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: file)
    let imported = try pubEnv.drafts.attachments.importFile(
      from: file, owner: owner, contentType: "image/png")
    #expect(
      FileManager.default.fileExists(
        atPath: try pubEnv.drafts.attachments.url(for: imported, owner: owner.id).path))
    try await fixture.service.remove(owner.id)
    #expect((try? pubEnv.drafts.attachments.url(for: imported, owner: owner.id)) == nil)
    try await AssemblyFixture.signIn(
      owner.id.userID, service: fixture.service, contexts: fixture.contexts)
    let relogged = try fixture.currentOwner()
    let reimported = try pubEnv.drafts.attachments.importFile(
      from: file, owner: relogged, contentType: "image/png")
    #expect(
      FileManager.default.fileExists(
        atPath: try pubEnv.drafts.attachments.url(for: reimported, owner: relogged.id).path))
  }

  /// A real `AccountService.commitCookies` rotation of an authentication cookie is persisted
  /// without superseding the session's other in-flight requests: their deliveries still commit
  /// into `TimelineStore` and `TimelineFileCache`.
  @Test @MainActor
  func realCookieRotationKeepsConcurrentDeliveriesOfTheSessionCommitting() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let owner = try fixture.currentOwner()
    let concurrent = try await fixture.service.beginRequest(owner: owner)
    let req = try await fixture.service.beginRequest(owner: owner)
    try await fixture.service.commitCookies(
      [CookieRecord(name: "ct0", value: "SYNTHETIC-ROTATED-R13", domain: ".x.com")],
      from: URL(string: "https://x.com/home")!, request: req)
    await fixture.service.finishRequest(req)
    try await fixture.service.validateRequest(concurrent)
    await fixture.service.finishRequest(concurrent)

    let target = UserIdentity(userID: "u-rotated-r13")
    let query = EntityLookup.userByID(target).queryIdentity(account: owner.id)
    let ticket = try await fixture.environment.core.store.beginEntityLookup(
      query: query, account: owner)
    let lease = RequestLease(
      credential: concurrent.lease.credential, queryGeneration: ticket.generation,
      requestID: ticket.requestID)
    var delta = EntityDelta()
    delta.relationships = [
      RelationshipPatch(
        account: owner.id, user: target, fetchedAt: .now, fields: [.following: .value(true)])
    ]
    _ = try await fixture.environment.core.store.commitEntityLookup(
      delta, ticket: ticket, lease: lease)
    let cacheTicket = try await fixture.environment.core.cache.prepareEntityWrite(
      query: query, owner: owner)
    _ = try await fixture.environment.core.cache.saveEntityLookup(
      relationship: UserRelationship(account: owner.id, user: target),
      profileArchive: nil, ticket: cacheTicket, order: 1,
      credentialRevision: concurrent.lease.credential.revision)
  }

  /// Guards R4: constructing two `ReadingEnvironment` instances sharing one `AccountService`
  /// must notify BOTH without overwriting earlier observers, and deallocating the second
  /// environment leaves the first environment's callbacks intact.
  @Test @MainActor
  func dualReadingEnvironmentsSharingAccountServiceBothReceiveLockAndKeepCommitting()
    async throws
  {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let postScene = UUID()
    await fixture.service.registerWindowAccount(accountA.id, sceneID: postScene)
    try await fixture.synchronize()

    // Construct a second ReadingEnvironment on the same AccountService.
    var secondEnv: ReadingEnvironment? = try ReadingEnvironment(
      persistence: fixture.persistence, service: fixture.service,
      root: fixture.base.appendingPathComponent("cache-dual"),
      preferences: fixture.environment.settings.preferences,
      attachmentsRoot: nil)
    _ = secondEnv

    // Unlock chat in env 1 and run real completeLogin -> env 1 MUST still be locked immediately!
    let scopeA = try #require(fixture.environment.scope(ifPresentFor: accountA))
    #expect(await scopeA.reading.chat.submitPIN(SyntheticChat.defaultPIN, rememberOnDevice: false))
    #expect(scopeA.reading.chat.keyringState != .locked)
    try await AssemblyFixture.signIn("100104", service: fixture.service, contexts: fixture.contexts)
    #expect(scopeA.reading.chat.keyringState == .locked)
    #expect(scopeA.reading.chat.conversations.isEmpty)
    #expect(
      try await fixture.environment.core.chatCoordinator.keyringState(for: accountA) == .locked)

    // Deallocate secondEnv; env 1 keeps committing across a real cookie rotation.
    secondEnv = nil
    try await fixture.service.select(accountA.id)
    try await fixture.synchronize()
    let refreshedA = try fixture.currentOwner()
    let req = try await fixture.service.beginRequest(owner: refreshedA)
    try await fixture.service.commitCookies(
      [CookieRecord(name: "ct0", value: "SYNTHETIC-DUAL-R13", domain: ".x.com")],
      from: URL(string: "https://x.com/home")!, request: req)
    await fixture.service.finishRequest(req)
    let target = UserIdentity(userID: "u-dual-r13")
    let query = EntityLookup.userByID(target).queryIdentity(account: refreshedA.id)
    let ticket = try await fixture.environment.core.store.beginEntityLookup(
      query: query, account: refreshedA)
    let lease = RequestLease(
      credential: req.lease.credential, queryGeneration: ticket.generation,
      requestID: ticket.requestID)
    var delta = EntityDelta()
    delta.relationships = [
      RelationshipPatch(
        account: refreshedA.id, user: target, fetchedAt: .now, fields: [.following: .value(true)])
    ]
    _ = try await fixture.environment.core.store.commitEntityLookup(
      delta, ticket: ticket, lease: lease)
    await fixture.service.unregisterWindowAccount(sceneID: postScene)
  }

  /// Guards R2 P2: protocol-wrapped `AttachmentStoring` on `AccountService` is reused directly by
  /// public `ReadingEnvironment`, and additional durable roots registered by short-lived
  /// environments are still cleaned on `AccountService.remove` after the environment deallocates.
  @Test @MainActor
  func protocolWrappedAttachmentsAndAdditionalDurableRootSurviveEnvironmentDeinit() async throws {
    struct ForwardingAttachments: AttachmentStoring {
      let base: AttachmentStore
      func importFile(from source: URL, owner: AccountID, contentType: String?) throws
        -> DraftAttachment
      { try base.importFile(from: source, owner: owner, contentType: contentType) }
      func importFile(from source: URL, owner: AccountRef, contentType: String?) throws
        -> DraftAttachment
      { try base.importFile(from: source, owner: owner, contentType: contentType) }
      func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
        try base.url(for: attachment, owner: owner)
      }
      func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws {
        try base.removeIfPresent(attachment, owner: owner)
      }
      func remove(_ attachment: DraftAttachment, owner: AccountID) throws {
        try base.remove(attachment, owner: owner)
      }
      func removeAccount(_ owner: AccountID) throws { try base.removeAccount(owner) }
      func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
        base.synchronize(owners, revision: revision)
      }
      func beginRemoval(_ owner: AccountID) { base.beginRemoval(owner) }
      func drainAndRemoveAccount(_ owner: AccountID) async throws {
        try await base.drainAndRemoveAccount(owner)
      }
    }

    let persistence = try await PersistenceActor.open(inMemory: true)
    let pointerStorage = InMemoryAccountPointerStorage()
    let base = URL.temporaryDirectory.appendingPathComponent("Roost-r2-wrap-\(UUID())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: base)
    }
    let root1 = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("durable-1"))
    let root2 = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("durable-2"))
    let realAttachments = AttachmentStore(root: root1.url, gated: true)
    let wrapped = ForwardingAttachments(base: realAttachments)
    let receipts = DurableAccountReceipts(root: root1)
    let contexts = AssemblyWebContexts()
    let service = AccountService(
      persistence: persistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: false, attachments: wrapped, durableReceipts: receipts)
    try await service.start()
    try await AssemblyFixture.signIn("100101", service: service, contexts: contexts)
    let owner = try #require(service.current?.accounts.first?.reference)

    // 1. Public ReadingEnvironment reuses protocol-wrapped `wrapped` directly -> import succeeds.
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    let pubEnv = try ReadingEnvironment(
      persistence: persistence, service: service,
      root: base.appendingPathComponent("cache-1"),
      preferences: prefs,
      attachmentsRoot: nil)
    let sample = base.appendingPathComponent("sample.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sample)
    let imported = try pubEnv.drafts.attachments.importFile(
      from: sample, owner: owner, contentType: "image/png")
    #expect(
      FileManager.default.fileExists(
        atPath: try realAttachments.url(for: imported, owner: owner.id).path))

    // 2. Short-lived ReadingEnvironment using `root2` registers `root2` on `receipts`; after it
    // deallocates, `service.remove` MUST still delete banner preparation files under `root2`.
    weak var weakShortLived: ReadingEnvironment?
    var bannerID: UUID?
    do {
      let shortLived = try ReadingEnvironment(
        persistence: persistence, service: service,
        root: base.appendingPathComponent("cache-2"),
        preferences: prefs,
        options: ReadingAssemblyOptions(dataRoot: root2))
      weakShortLived = shortLived
      let id = try shortLived.core.listBannerFiles.begin(owner: owner)
      try shortLived.core.listBannerFiles.withDirectory(id, owner: owner) { dir in
        try Data([0xFF, 0xD8]).write(to: dir.appendingPathComponent("\(UUID().uuidString).jpg"))
      }
      bannerID = id
    }
    #expect(weakShortLived == nil)
    let createdBannerID = try #require(bannerID)
    let bannerFilesUnderRoot2 = root2.url.appendingPathComponent(
      "ListBannerPreparation/files/\(createdBannerID.uuidString)", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: bannerFilesUnderRoot2.path))

    try await service.remove(owner.id)
    #expect(!FileManager.default.fileExists(atPath: bannerFilesUnderRoot2.path))
    #expect((try? realAttachments.url(for: imported, owner: owner.id)) == nil)

    // 3. R2 P2: Persisted additional root survives rebuilding DurableAccountReceipts + AccountService,
    // while a throwing ReadingEnvironment.init (bad cachePolicy) NEVER registers its dataRoot.
    let root3 = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("durable-3"))
    let rootFailed = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("durable-failed"))
    try await AssemblyFixture.signIn("100102", service: service, contexts: contexts)
    let owner2 = try #require(service.current?.accounts.first?.reference)
    let badPolicy = TimelineCachePolicy(
      readFreshness: -1, retention: 0, cleanupInterval: 0, byteCapacity: 0, maximumEntryBytes: 0,
      memoryEntries: 0)
    #expect(throws: TimelineCacheError.invalidPolicy) {
      _ = try ReadingEnvironment(
        persistence: persistence, service: service,
        root: base.appendingPathComponent("cache-fail"),
        preferences: prefs,
        options: ReadingAssemblyOptions(
          dataRoot: rootFailed,
          configuration: ReadingConfiguration(
            backend: ReadingConfiguration.production.backend, cachePolicy: badPolicy)))
    }
    let failedJournal = ListBannerFileJournal(root: rootFailed)
    let failedBannerID = try failedJournal.begin(owner: owner2)
    let failedBannerDir = rootFailed.url.appendingPathComponent(
      "ListBannerPreparation/files/\(failedBannerID.uuidString)", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: failedBannerDir.path))

    let persistedBannerID: UUID = try {
      let env3 = try ReadingEnvironment(
        persistence: persistence, service: service,
        root: base.appendingPathComponent("cache-3"),
        preferences: prefs,
        options: ReadingAssemblyOptions(dataRoot: root3))
      return try env3.core.listBannerFiles.begin(owner: owner2)
    }()
    let root3BannerDir = root3.url.appendingPathComponent(
      "ListBannerPreparation/files/\(persistedBannerID.uuidString)", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: root3BannerDir.path))

    // Reconstruct DurableAccountReceipts + AccountService (cold restart): root3 MUST be cleaned
    // on removal, while rootFailed (whose init threw) MUST remain untouched.
    let restartedReceipts = DurableAccountReceipts(root: root1)
    let restartedService = AccountService(
      persistence: persistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: false, attachments: wrapped, durableReceipts: restartedReceipts)
    try await restartedService.start()
    try await restartedService.remove(owner2.id)
    #expect(!FileManager.default.fileExists(atPath: root3BannerDir.path))
    #expect(FileManager.default.fileExists(atPath: failedBannerDir.path))

    // 4. R2 P2-3: Protocol-wrapped `AccountReceiptRemoving` passed to AccountService + file-backed
    // PersistenceActor survives cold service reconstruction (reopening DB without creating a 2nd
    // ReadingEnvironment) and still deletes banner files under `root4`.
    struct ForwardingReceipts: AccountReceiptRemoving {
      let base: DurableAccountReceipts
      func removeAccount(_ owner: AccountID) throws { try base.removeAccount(owner) }
      func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
        base.synchronize(owners, revision: revision)
      }
      func beginRemoval(_ owner: AccountID) { base.beginRemoval(owner) }
      func drainAndRemoveAccount(_ owner: AccountID) async throws {
        try await base.drainAndRemoveAccount(owner)
      }
    }
    let dbURL = base.appendingPathComponent("file-backed/roost.store")
    let filePersistence = try await PersistenceActor.open(url: dbURL)
    let fileSecrets = AssemblySecrets()
    let root4 = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("durable-4"))
    let wrappedReceipts = ForwardingReceipts(base: DurableAccountReceipts(root: root1))
    let wrappedService = AccountService(
      persistence: filePersistence, vault: CredentialVault(store: fileSecrets),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: false, attachments: wrapped, durableReceipts: wrappedReceipts)
    try await wrappedService.start()
    try await AssemblyFixture.signIn("100103", service: wrappedService, contexts: contexts)
    let owner3 = try #require(wrappedService.current?.accounts.first?.reference)
    let cache4Root = base.appendingPathComponent("cache-4")
    let snapshotUser = UserIdentity(userID: "u-cold-cache4")
    let snapshotQuery = EntityLookup.userByID(snapshotUser).queryIdentity(account: owner3.id)
    let wrappedBannerID: UUID = try await {
      let env4 = try ReadingEnvironment(
        persistence: filePersistence, service: wrappedService,
        root: cache4Root,
        preferences: prefs,
        options: ReadingAssemblyOptions(dataRoot: root4))
      await env4.core.cache.synchronizeAccount(owner3)
      let cacheTicket = try await env4.core.cache.prepareEntityWrite(
        query: snapshotQuery, owner: owner3)
      var rel = UserRelationship(account: owner3.id, user: snapshotUser)
      rel.fields[.following] = true
      var rec = UserRecord(id: snapshotUser)
      rec.username = "cold_cache4"
      let arch = TimelineArchive(
        query: snapshotQuery, users: [rec], relationships: [rel], fetchedAt: Date())
      _ = try await env4.core.cache.saveEntityLookup(
        relationship: rel, profileArchive: arch, ticket: cacheTicket, order: 1,
        credentialRevision: 1)
      return try env4.core.listBannerFiles.begin(owner: owner3)
    }()
    let root4BannerDir = root4.url.appendingPathComponent(
      "ListBannerPreparation/files/\(wrappedBannerID.uuidString)", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: root4BannerDir.path))
    // Reopen file-backed DB and reconstruct AccountService with a fresh protocol wrapper, then
    // remove BEFORE constructing any new ReadingEnvironment -> BOTH `root4` banner files AND
    // `cache-4` timeline snapshots MUST be deleted!
    let reopenedFilePersistence = try await PersistenceActor.open(url: dbURL)
    let coldWrappedService = AccountService(
      persistence: reopenedFilePersistence, vault: CredentialVault(store: fileSecrets),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: false, attachments: wrapped,
      durableReceipts: ForwardingReceipts(base: DurableAccountReceipts(root: root1)))
    try await coldWrappedService.start()
    try await coldWrappedService.remove(owner3.id)
    #expect(!FileManager.default.fileExists(atPath: root4BannerDir.path))
    let reopenedCache4 = try TimelineFileCache(root: cache4Root)
    await reopenedCache4.synchronizeAccount(owner3)
    if case .hit = try await reopenedCache4.read(query: snapshotQuery, owner: owner3) {
      Issue.record("Cold-restarted service removal must wipe persisted timeline cache snapshots")
    }
  }

  /// Guards P2-2: unregistering an account's last secondary window immediately advances
  /// `AccountService.credentialAuthority` so stale-generation deliveries are rejected, while a
  /// routine main-window switch keeps the departing account's generation admitted.
  @Test @MainActor
  func departingLastVisibleWindowAdvancesCredentialAuthorityImmediately() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let accountA = try fixture.currentOwner()
    let accountBID = AccountID(userID: "100102")
    let postScene = UUID()

    // 1. Main switch A -> B while A has a surviving secondary window keeps A's generation current.
    await fixture.service.registerWindowAccount(accountA.id, sceneID: postScene)
    let genWithSecondary = try #require(
      fixture.service.current?.accounts.first(where: { $0.id == accountA.id })?.reference)
    try await fixture.service.select(accountBID)
    #expect(fixture.service.credentialAuthority.isCurrent(account: genWithSecondary, revision: 1))

    // 2. Closing A's last secondary window advances A's generation and rejects the old generation.
    await fixture.service.unregisterWindowAccount(sceneID: postScene)
    #expect(!fixture.service.credentialAuthority.isCurrent(account: genWithSecondary, revision: 1))
    // Confirmed overlay write with the departed generation must also be rejected immediately
    // without poisoning overlay state before ReadingEnvironment.synchronize runs.
    var staleRel = UserRelationship(account: accountA.id, user: UserIdentity(userID: "u-stale-rel"))
    staleRel.fields[.muted] = true
    await #expect(throws: TimelineCacheError.superseded) {
      try await fixture.environment.core.cache.saveRelationship(staleRel, owner: genWithSecondary)
    }

    // 3. A routine main-window switch away from A keeps A's generation: only its page requests
    // end, while its scope and confirmed data stay A's.
    try await fixture.service.select(accountA.id)
    let genNoSecondary = try #require(
      fixture.service.current?.accounts.first(where: { $0.id == accountA.id })?.reference)
    #expect(fixture.service.credentialAuthority.isCurrent(account: genNoSecondary, revision: 1))
    try await fixture.service.select(accountBID)
    #expect(fixture.service.credentialAuthority.isCurrent(account: genNoSecondary, revision: 1))
    #expect(
      fixture.service.current?.accounts.first(where: { $0.id == accountA.id })?.reference
        == genNoSecondary)
  }

  /// Guards R9 P2: cancelling the sole caller of `sweepOrphanWebContextsIfNeeded()` cancels the
  /// inner sweep task before deleting orphan stores (leaving it retriable), while cancelling one
  /// of two concurrent callers lets the surviving caller complete the sweep.
  @Test @MainActor
  func orphanWebContextSweepCancelsWhenSoleCallerCancelsAndCompletesWhenSiblingSurvives()
    async throws
  {
    @MainActor final class PausingWebContexts: WebContextStore {
      private var ids: Set<UUID> = []
      var removeCount = 0
      var pauseIdentifiers = true
      let identifiersEntered = AsyncStream<Void>.makeStream()
      private var continuation: CheckedContinuation<Void, Never>?
      private var released = false
      func add(_ id: UUID) { ids.insert(id) }
      func releaseIdentifiers() {
        released = true
        continuation?.resume()
        continuation = nil
      }
      func resetPause() {
        pauseIdentifiers = true
        released = false
      }
      func identifiers() async -> [UUID] {
        if pauseIdentifiers {
          pauseIdentifiers = false
          identifiersEntered.continuation.yield(())
          if !released {
            await withCheckedContinuation { continuation = $0 }
          }
        }
        return Array(ids)
      }
      func remove(_ id: UUID) async throws {
        removeCount += 1
        ids.remove(id)
      }
    }

    let persistence = try await PersistenceActor.open(inMemory: true)
    let pointerStorage = InMemoryAccountPointerStorage()
    let base = URL.temporaryDirectory.appendingPathComponent("Roost-r9-cancel-\(UUID())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: base)
    }
    let contexts = PausingWebContexts()
    let orphanID = UUID()
    contexts.add(orphanID)
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("attachments"))
    let service = AccountService(
      persistence: persistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: true, attachments: AttachmentStore(root: dataRoot.url),
      durableReceipts: DurableAccountReceipts(root: dataRoot))
    try await service.start()

    // Case 1: sole caller cancels -> inner sweep stops before removing orphan, AND a fresh caller
    // arriving while the cancelled worker is still unwinding completes the sweep on its FIRST call.
    var iter = contexts.identifiersEntered.stream.makeAsyncIterator()
    let soleCaller = Task { await service.sweepOrphanWebContextsIfNeeded() }
    _ = await iter.next()
    soleCaller.cancel()
    try await Task.sleep(for: .milliseconds(20))
    let freshCaller = Task { await service.sweepOrphanWebContextsIfNeeded() }
    try await Task.sleep(for: .milliseconds(20))
    contexts.releaseIdentifiers()
    await soleCaller.value
    await freshCaller.value
    #expect(contexts.removeCount == 1)
    #expect(await contexts.identifiers().isEmpty)

    // Case 2: two concurrent callers; cancelling caller 1 lets caller 2 finish deleting the orphan.
    let orphan2 = UUID()
    contexts.add(orphan2)
    let service2 = AccountService(
      persistence: persistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(storage: pointerStorage), webContexts: contexts,
      ownsAllWebContexts: true, attachments: AttachmentStore(root: dataRoot.url),
      durableReceipts: DurableAccountReceipts(root: dataRoot))
    try await service2.start()
    contexts.resetPause()
    let caller1 = Task { await service2.sweepOrphanWebContextsIfNeeded() }
    _ = await iter.next()
    let caller2 = Task { await service2.sweepOrphanWebContextsIfNeeded() }
    try await Task.sleep(for: .milliseconds(20))
    caller1.cancel()
    try await Task.sleep(for: .milliseconds(20))
    contexts.releaseIdentifiers()
    await caller1.value
    await caller2.value
    #expect(contexts.removeCount == 2)
    #expect(await contexts.identifiers().isEmpty)
  }

  /// Guards Round 8 P1 (same-parent-directory multi-DB manifest isolation), reopened init-failure
  /// transactional rollback, legacy snapshot pending-removal recovery on `start()` without a
  /// manifest, and immediate same-ID re-login warm LRU invalidation while preserving normal window
  /// switching warm hits.
  @Test @MainActor
  func multiDBIsolationTransactionalInitRollbackLegacyStartupRecoveryAndReloginWarmInvalidation()
    async throws
  {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-r9-env-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

    let prefsPersistence = try await PersistenceActor.open(
      url: base.appendingPathComponent("prefs.store"))
    let prefs = PreferencesModel(store: PreferenceStore(persistence: prefsPersistence))
    let sharedDBDir = base.appendingPathComponent("shared-db-dir", isDirectory: true)
    try FileManager.default.createDirectory(at: sharedDBDir, withIntermediateDirectories: true)

    // 1. Round 8 P1: Two independent SQLite databases living in the SAME parent directory with
    // identical AccountID MUST NOT share root manifests or delete each other's banners/snapshots.
    let dbA = sharedDBDir.appendingPathComponent("alpha.store")
    let dbB = sharedDBDir.appendingPathComponent("beta.store")
    let persistenceA = try await PersistenceActor.open(url: dbA)
    let persistenceB = try await PersistenceActor.open(url: dbB)
    let primA = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("primA", isDirectory: true))
    let primB = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("primB", isDirectory: true))
    let extraA = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("extraA", isDirectory: true))
    let extraB = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("extraB", isDirectory: true))
    let cacheA = base.appendingPathComponent("cacheA", isDirectory: true)
    let cacheB = base.appendingPathComponent("cacheB", isDirectory: true)
    let contextsA = AssemblyWebContexts()
    let contextsB = AssemblyWebContexts()
    let serviceA = AccountService(
      persistence: persistenceA, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(),
      webContexts: contextsA, ownsAllWebContexts: false,
      attachments: AttachmentStore(root: primA.url),
      durableReceipts: DurableAccountReceipts(root: primA))
    let serviceB = AccountService(
      persistence: persistenceB, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(),
      webContexts: contextsB, ownsAllWebContexts: false,
      attachments: AttachmentStore(root: primB.url),
      durableReceipts: DurableAccountReceipts(root: primB))
    try await serviceA.start()
    try await serviceB.start()
    try await AssemblyFixture.signIn("100201", service: serviceA, contexts: contextsA)
    try await AssemblyFixture.signIn("100201", service: serviceB, contexts: contextsB)
    let ownerA = try #require(serviceA.current?.accounts.first?.reference)
    let ownerB = try #require(serviceB.current?.accounts.first?.reference)
    let targetUser = UserIdentity(userID: "u-multi-db")
    let queryA = EntityLookup.userByID(targetUser).queryIdentity(account: ownerA.id)
    let queryB = EntityLookup.userByID(targetUser).queryIdentity(account: ownerB.id)

    let bannerA: UUID = try await {
      let envA = try ReadingEnvironment(
        persistence: persistenceA, service: serviceA, root: cacheA, preferences: prefs,
        options: ReadingAssemblyOptions(dataRoot: extraA))
      await envA.core.cache.synchronizeAccount(ownerA)
      let t = try await envA.core.cache.prepareEntityWrite(query: queryA, owner: ownerA)
      var rel = UserRelationship(account: ownerA.id, user: targetUser)
      rel.fields[.following] = true
      var rec = UserRecord(id: targetUser)
      rec.username = "alpha_user"
      _ = try await envA.core.cache.saveEntityLookup(
        relationship: rel,
        profileArchive: TimelineArchive(
          query: queryA, users: [rec], relationships: [rel], fetchedAt: Date()),
        ticket: t, order: 1, credentialRevision: 1)
      let id = try envA.core.listBannerFiles.begin(owner: ownerA)
      await envA.core.cache.close()
      return id
    }()
    let bannerB: UUID = try await {
      let envB = try ReadingEnvironment(
        persistence: persistenceB, service: serviceB, root: cacheB, preferences: prefs,
        options: ReadingAssemblyOptions(dataRoot: extraB))
      await envB.core.cache.synchronizeAccount(ownerB)
      let t = try await envB.core.cache.prepareEntityWrite(query: queryB, owner: ownerB)
      var rel = UserRelationship(account: ownerB.id, user: targetUser)
      rel.fields[.following] = true
      var rec = UserRecord(id: targetUser)
      rec.username = "beta_user"
      _ = try await envB.core.cache.saveEntityLookup(
        relationship: rel,
        profileArchive: TimelineArchive(
          query: queryB, users: [rec], relationships: [rel], fetchedAt: Date()),
        ticket: t, order: 1, credentialRevision: 1)
      let id = try envB.core.listBannerFiles.begin(owner: ownerB)
      await envB.core.cache.close()
      return id
    }()
    let bannerADir = extraA.url.appendingPathComponent(
      "ListBannerPreparation/files/\(bannerA.uuidString)", isDirectory: true)
    let bannerBDir = extraB.url.appendingPathComponent(
      "ListBannerPreparation/files/\(bannerB.uuidString)", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: bannerADir.path))
    #expect(FileManager.default.fileExists(atPath: bannerBDir.path))

    // Remove account ONLY from DB A -> A's files disappear, B's account row, banner, and snapshot
    // remain completely intact!
    try await serviceA.remove(ownerA.id)
    #expect(serviceA.current?.accounts.isEmpty == true)
    #expect(!FileManager.default.fileExists(atPath: bannerADir.path))
    let coldCacheA = try TimelineFileCache(root: cacheA)
    await coldCacheA.synchronizeAccount(ownerA)
    if case .hit = try await coldCacheA.read(query: queryA, owner: ownerA) {
      Issue.record("Removed DB A account snapshot must be deleted")
    }
    #expect(serviceB.current?.accounts.count == 1)
    #expect(FileManager.default.fileExists(atPath: bannerBDir.path))
    let coldCacheB = try TimelineFileCache(root: cacheB)
    await coldCacheB.synchronizeAccount(ownerB)
    if case .hit(let loadedB, _) = try await coldCacheB.read(query: queryB, owner: ownerB) {
      #expect(loadedB.users.first?.username == "beta_user")
    } else {
      Issue.record("Removing from DB A must NEVER delete DB B's timeline snapshot")
    }

    // 2. Reopened Init-Failure P2: failing the 2nd manifest write during ReadingEnvironment.init
    // rolls back manifest #1 so removal never deletes a pre-existing banner under the failed root.
    let dbRollback = base.appendingPathComponent("rollback/roost.store")
    let rollbackPersistence = try await PersistenceActor.open(url: dbRollback)
    let rollbackPrimary = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("rollback-primary", isDirectory: true))
    let rollbackCandidate = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("rollback-candidate", isDirectory: true))
    let rollbackContexts = AssemblyWebContexts()
    let rollbackService = AccountService(
      persistence: rollbackPersistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(),
      webContexts: rollbackContexts, ownsAllWebContexts: false,
      attachments: AttachmentStore(root: rollbackPrimary.url),
      durableReceipts: DurableAccountReceipts(root: rollbackPrimary))
    try await rollbackService.start()
    try await AssemblyFixture.signIn("100202", service: rollbackService, contexts: rollbackContexts)
    let rollbackOwner = try #require(rollbackService.current?.accounts.first?.reference)
    let preplacedBannerID = try ListBannerFileJournal(root: rollbackCandidate).begin(
      owner: rollbackOwner)
    let preplacedBannerDir = rollbackCandidate.url.appendingPathComponent(
      "ListBannerPreparation/files/\(preplacedBannerID.uuidString)", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: preplacedBannerDir.path))
    // Block the DB-scoped service manifest path with a directory so manifest #2 fails.
    let blockingServiceManifest = URL(fileURLWithPath: dbRollback.path + ".roost-roots-v1.json")
    try FileManager.default.createDirectory(
      at: blockingServiceManifest, withIntermediateDirectories: true)
    #expect(throws: (any Error).self) {
      _ = try ReadingEnvironment(
        persistence: rollbackPersistence, service: rollbackService,
        root: base.appendingPathComponent("rollback-cache", isDirectory: true), preferences: prefs,
        options: ReadingAssemblyOptions(dataRoot: rollbackCandidate))
    }
    let fenceManifest = rollbackPrimary.url.appendingPathComponent("additional-roots-v1.json")
    if FileManager.default.fileExists(atPath: fenceManifest.path) {
      let raw = try Data(contentsOf: fenceManifest)
      let paths = try JSONDecoder().decode([String].self, from: raw)
      #expect(!paths.contains(rollbackCandidate.url.path))
    }
    try FileManager.default.removeItem(at: blockingServiceManifest)
    try await rollbackService.remove(rollbackOwner.id)
    #expect(FileManager.default.fileExists(atPath: preplacedBannerDir.path))

    // 3. Round 8 Legacy Snapshot Startup Recovery P2: pending removal recovered on `start()`
    // deletes legacy snapshots under `defaultCacheRoot` even when no `.roost-roots-v1.json` exists.
    let dbLegacy = base.appendingPathComponent("legacy/roost.store")
    let legacyPersistence = try await PersistenceActor.open(url: dbLegacy)
    let legacyPrimary = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("legacy-primary", isDirectory: true))
    let legacyCacheRoot = base.appendingPathComponent("legacy-cache", isDirectory: true)
    let legacyContexts = AssemblyWebContexts()
    let legacySecrets = AssemblySecrets()
    let legacyPointerStorage = InMemoryAccountPointerStorage()
    let seedService = AccountService(
      persistence: legacyPersistence, vault: CredentialVault(store: legacySecrets),
      pointer: ActiveAccountPointer.inMemory(storage: legacyPointerStorage),
      webContexts: legacyContexts, ownsAllWebContexts: false,
      attachments: AttachmentStore(root: legacyPrimary.url),
      durableReceipts: DurableAccountReceipts(root: legacyPrimary))
    try await seedService.start()
    try await AssemblyFixture.signIn("100203", service: seedService, contexts: legacyContexts)
    let legacyOwner = try #require(seedService.current?.accounts.first?.reference)
    let legacyUser = UserIdentity(userID: "u-legacy-snap")
    let legacyQuery = EntityLookup.userByID(legacyUser).queryIdentity(account: legacyOwner.id)
    let seedCache = try TimelineFileCache(root: legacyCacheRoot)
    await seedCache.synchronizeAccount(legacyOwner)
    let seedTicket = try await seedCache.prepareWrite(query: legacyQuery, owner: legacyOwner)
    try await seedCache.write(
      TimelineArchive(query: legacyQuery, users: [UserRecord(id: legacyUser)], fetchedAt: Date()),
      ticket: seedTicket)
    await seedCache.close()
    let manifestPath = dbLegacy.path + ".roost-roots-v1.json"
    #expect(!FileManager.default.fileExists(atPath: manifestPath))
    let legacyBatch = try await legacyPersistence.loadAccounts()
    let revision = try #require(
      legacyBatch.accounts.first(where: { $0.registration.id == legacyOwner.id })?.revision)
    _ = try await legacyPersistence.beginRemoval(account: legacyOwner.id, expected: revision)
    // Cold restart with `defaultCacheRoot: legacyCacheRoot` and NO manifest -> start() cleans it!
    let reopenedLegacyPersistence = try await PersistenceActor.open(url: dbLegacy)
    let recoveringService = AccountService(
      persistence: reopenedLegacyPersistence, vault: CredentialVault(store: legacySecrets),
      pointer: ActiveAccountPointer.inMemory(storage: legacyPointerStorage),
      webContexts: legacyContexts, ownsAllWebContexts: false,
      attachments: AttachmentStore(root: legacyPrimary.url),
      durableReceipts: DurableAccountReceipts(root: legacyPrimary),
      defaultCacheRoot: legacyCacheRoot)
    try await recoveringService.start()
    #expect(recoveringService.current?.accounts.isEmpty == true)
    #expect(try await reopenedLegacyPersistence.pendingRemovals().isEmpty)
    let coldLegacyCache = try TimelineFileCache(root: legacyCacheRoot)
    await coldLegacyCache.synchronizeAccount(legacyOwner)
    if case .hit = try await coldLegacyCache.read(query: legacyQuery, owner: legacyOwner) {
      Issue.record("Legacy defaultCacheRoot snapshot must be wiped during start() pending recovery")
    }

    // 4. Round 8 Same-ID Re-login Warm LRU Invalidation P2: normal A->B->A switch keeps warm cache,
    // while removing A and immediately re-logging in same ID invalidates warm LRU before maintenance.
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let owner1 = try fixture.currentOwner()
    let otherID = AccountID(userID: "100102")
    let warmUser = UserIdentity(userID: "u-warm-relogin")
    let warmQuery = EntityLookup.userByID(warmUser).queryIdentity(account: owner1.id)
    let warmTicket = try await fixture.environment.core.cache.prepareWrite(
      query: warmQuery, owner: owner1)
    var warmRec = UserRecord(id: warmUser)
    warmRec.username = "before_removal"
    try await fixture.environment.core.cache.write(
      TimelineArchive(query: warmQuery, users: [warmRec], fetchedAt: Date()), ticket: warmTicket)
    // Normal switch A -> B -> A retains warm LRU hit!
    try await fixture.service.select(otherID)
    try await fixture.service.select(owner1.id)
    let ownerAfterSwitch = try #require(
      fixture.service.current?.accounts.first(where: { $0.id == owner1.id })?.reference)
    if case .hit(let loaded, _) = try await fixture.environment.core.cache.read(
      query: warmQuery, owner: ownerAfterSwitch)
    {
      #expect(loaded.users.first?.username == "before_removal")
    } else {
      Issue.record("Normal window switch without removal must preserve warm LRU cache")
    }
    // Record a confirmed post-deletion fact in TimelineStore before removal so we verify neither
    // merged snapshots nor re-bound TimelineStore snapshots leak old deleted facts into re-login.
    let preRemovalDeletedPost = PostIdentity(provider: owner1.id.provider, postID: "p-pre-removal")
    await fixture.environment.core.store.synchronizeAccount(ownerAfterSwitch)
    try await fixture.environment.core.store.applyPostDeletion(
      preRemovalDeletedPost, account: ownerAfterSwitch)

    // Remove A and immediately re-login same ID -> BEFORE maintenance/clear runs, warm cache misses!
    try await fixture.service.remove(owner1.id)
    let staleRemovalSnapshot = try #require(fixture.service.current)
    try await AssemblyFixture.signIn(
      owner1.id.userID, service: fixture.service, contexts: fixture.contexts)
    let ownerRelogin = try #require(
      fixture.service.current?.accounts.first(where: { $0.id == owner1.id })?.reference)
    #expect(ownerRelogin.sessionGeneration > ownerAfterSwitch.sessionGeneration)
    if case .hit = try await fixture.environment.core.cache.read(
      query: warmQuery, owner: ownerRelogin)
    {
      Issue.record("Immediate same-ID re-login must invalidate warm LRU before maintenance runs")
    }
    // Subsequent write under the re-logged-in generation succeeds and reads cleanly warm & cold.
    let postReloginTicket = try await fixture.environment.core.cache.prepareWrite(
      query: warmQuery, owner: ownerRelogin)
    var newRec = UserRecord(id: warmUser)
    newRec.username = "after_relogin"
    try await fixture.environment.core.cache.write(
      TimelineArchive(query: warmQuery, users: [newRec], fetchedAt: Date()),
      ticket: postReloginTicket)
    if case .hit(let loadedNew, _) = try await fixture.environment.core.cache.read(
      query: warmQuery, owner: ownerRelogin)
    {
      #expect(loadedNew.users.first?.username == "after_relogin")
    } else {
      Issue.record("Re-logged-in generation must be able to write and read fresh snapshots")
    }
    // Round 10/12 P2: Delivering the stale removal snapshot BEFORE the latest re-login snapshot
    // MUST NOT wipe the re-logged-in generation's newly written disk/warm snapshot or custom
    // timeline sources, and a delayed post deletion from the pre-removal generation (even after
    // `removalEpoch` was already observed) MUST throw `.superseded` and never enter `deletedPosts`.
    let customStore = CustomTimelineSourceStore(persistence: fixture.persistence)
    let customURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticRelogin12/SearchTimeline?variables=%7B%22rawQuery%22%3A%22relogin%22%7D"
      ))
    let customCandidate = try CustomTimelineSourceValidator.parseCandidate(
      method: "GET", url: customURL)
    let reloginCustomSource = try CustomTimelineSource(
      account: ownerRelogin.id, title: "Relogin Feed", candidate: customCandidate,
      pinnedToHome: false)
    _ = try await customStore.save(reloginCustomSource, owner: ownerRelogin)

    // Consume `removalEpoch` in TimelineStore first via a rejected old-gen bind, then verify a
    // delayed `applyPostDeletion` for the pre-removal generation is STILL rejected!
    let delayedOldPost = PostIdentity(provider: owner1.id.provider, postID: "p-delayed-old-gen")
    await #expect(throws: OwnershipError.superseded) {
      _ = try await fixture.environment.core.store.bind(
        slotID: UUID(), query: warmQuery, account: ownerAfterSwitch)
    }
    await #expect(throws: OwnershipError.superseded) {
      try await fixture.environment.core.store.applyPostDeletion(
        delayedOldPost, account: ownerAfterSwitch)
    }

    await fixture.environment.synchronize(staleRemovalSnapshot)
    try await fixture.synchronize()
    // Even direct stale `retainAccounts([otherID])` on the cache, `clearIfNotActive` / stale
    // `retainAccounts` on `mediaLayouts`, and direct empty `retainAccounts([])` on
    // `CustomTimelineSourceStore` and `ReadingHistoryStore` MUST NOT delete `ownerRelogin`'s live
    // re-logged-in data!
    let reloginMediaKey = "https://pbs.twimg.com/media/relogin_160x90.jpg"
    _ = try await fixture.environment.core.mediaLayouts.record(
      width: 160, height: 90, for: reloginMediaKey, owner: ownerRelogin)
    try await fixture.environment.core.mediaLayouts.clearIfNotActive(account: ownerRelogin.id)
    try await fixture.environment.core.mediaLayouts.retainAccounts([otherID])
    let coldMediaLayouts = MediaLayoutLockStore(
      root: fixture.base.appendingPathComponent("cache"))
    let preservedRatio = try #require(
      await coldMediaLayouts.aspectRatio(for: reloginMediaKey, account: ownerRelogin.id))
    #expect(abs(preservedRatio - (160.0 / 90.0)) < 0.0001)

    try await customStore.retainAccounts([])
    try await fixture.environment.core.history.retainAccounts([])
    try await fixture.environment.core.cache.retainAccounts([otherID])
    let survivingSources = try await customStore.list(owner: ownerRelogin)
    #expect(survivingSources.contains(where: { $0.id == reloginCustomSource.id }))
    let reloginBinding = try await fixture.environment.core.store.bind(
      slotID: UUID(), query: warmQuery, account: ownerRelogin)
    let reloginSnapshot = try await fixture.environment.core.store.snapshot(reloginBinding)
    #expect(!reloginSnapshot.deletedPosts.contains(preRemovalDeletedPost))
    #expect(!reloginSnapshot.deletedPosts.contains(delayedOldPost))

    // Round 12 P2: Standalone `TimelineStore()` (no shared authority) MUST preserve a monotonic
    // retired generation floor across `removeAccount` so older gen 1 bindings/lookups and
    // pre-rebind deletions are rejected while new gen 3 binds cleanly.
    let standaloneStore = TimelineStore()
    let standaloneID = AccountID(userID: "100299")
    let sGen1 = AccountRef(id: standaloneID, sessionGeneration: 1)
    let sGen2 = AccountRef(id: standaloneID, sessionGeneration: 2)
    let sGen3 = AccountRef(id: standaloneID, sessionGeneration: 3)
    let sQuery = QueryIdentity(account: standaloneID, timeline: .home)
    let sPost = PostIdentity(provider: standaloneID.provider, postID: "p-standalone-stale")
    await standaloneStore.synchronizeAccount(sGen1)
    await standaloneStore.synchronizeAccount(sGen2)
    await standaloneStore.removeAccount(standaloneID)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await standaloneStore.bind(slotID: UUID(), query: sQuery, account: sGen1)
    }
    await #expect(throws: OwnershipError.superseded) {
      _ = try await standaloneStore.beginEntityLookup(query: sQuery, account: sGen1)
    }
    await #expect(throws: OwnershipError.superseded) {
      try await standaloneStore.applyPostDeletion(sPost, account: sGen1)
    }
    await #expect(throws: OwnershipError.superseded) {
      try await standaloneStore.applyPostDeletion(sPost, account: sGen2)
    }
    let sGen3Binding = try await standaloneStore.bind(slotID: UUID(), query: sQuery, account: sGen3)
    #expect(try await standaloneStore.snapshot(sGen3Binding).deletedPosts.isEmpty)
    if case .hit(let loadedAfterSync, _) = try await fixture.environment.core.cache.read(
      query: warmQuery, owner: ownerRelogin)
    {
      #expect(loadedAfterSync.users.first?.username == "after_relogin")
    } else {
      Issue.record(
        "Late removal notification must not wipe freshly written re-login snapshot (warm)")
    }
    await fixture.environment.core.cache.close()
    let coldAfterSync = try TimelineFileCache(
      root: fixture.base.appendingPathComponent("cache"))
    await coldAfterSync.synchronizeAccount(ownerRelogin)
    if case .hit(let coldLoaded, _) = try await coldAfterSync.read(
      query: warmQuery, owner: ownerRelogin)
    {
      #expect(coldLoaded.users.first?.username == "after_relogin")
    } else {
      Issue.record(
        "Late removal notification must not wipe freshly written re-login snapshot (cold)")
    }

    // 5. Round 9 P2 · Staged uncommitted fence manifest entry (simulating cancellation or
    // permanent rollback outage before service manifest commit) MUST NOT delete pre-existing banner.
    let stagedDB = base.appendingPathComponent("staged-uncommitted/roost.store")
    let stagedPersistence = try await PersistenceActor.open(url: stagedDB)
    let stagedPrimary = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("staged-primary", isDirectory: true))
    let stagedCandidate = try ApplicationSupportRoot.temporaryForTesting(
      base.appendingPathComponent("staged-candidate", isDirectory: true))
    let stagedContexts = AssemblyWebContexts()
    let stagedService = AccountService(
      persistence: stagedPersistence, vault: CredentialVault(store: AssemblySecrets()),
      pointer: ActiveAccountPointer.inMemory(),
      webContexts: stagedContexts, ownsAllWebContexts: false,
      attachments: AttachmentStore(root: stagedPrimary.url),
      durableReceipts: DurableAccountReceipts(root: stagedPrimary))
    try await stagedService.start()
    try await AssemblyFixture.signIn("100205", service: stagedService, contexts: stagedContexts)
    let stagedOwner = try #require(stagedService.current?.accounts.first?.reference)
    let stagedBannerID = try ListBannerFileJournal(root: stagedCandidate).begin(owner: stagedOwner)
    let stagedBannerDir = stagedCandidate.url.appendingPathComponent(
      "ListBannerPreparation/files/\(stagedBannerID.uuidString)", isDirectory: true)
    let stagedServiceManifest = URL(fileURLWithPath: stagedDB.path + ".roost-roots-v1.json")
    // Write a staged-uncommitted fence manifest whose token is NOT in `stagedServiceManifest`.
    try FileManager.default.createDirectory(
      at: stagedPrimary.url, withIntermediateDirectories: true)
    let uncommittedFenceJSON = """
      {"committed":[],"staged":[{"commitFile":"\(stagedServiceManifest.path)","path":"\(stagedCandidate.url.path)","token":"\(UUID().uuidString)"}]}
      """
    try Data(uncommittedFenceJSON.utf8).write(
      to: stagedPrimary.url.appendingPathComponent("additional-roots-v1.json"))
    try await stagedService.remove(stagedOwner.id)
    #expect(FileManager.default.fileExists(atPath: stagedBannerDir.path))
  }

  @Test @MainActor func memoryWarningObserverTriggersOnNotificationAndUnregistersOnDeinit() async {
    let center = NotificationCenter()
    let name = Notification.Name("RoostTestMemoryWarning.\(UUID().uuidString)")
    var calls = 0
    var observer: MemoryWarningObserver? = MemoryWarningObserver(
      center: center, notificationName: name
    ) {
      calls += 1
    }
    _ = observer

    center.post(name: name, object: nil)
    for _ in 0..<20 where calls == 0 {
      await Task.yield()
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(calls == 1)

    await observer?.handleMemoryWarning().value
    #expect(calls == 2)

    observer = nil
    center.post(name: name, object: nil)
    try? await Task.sleep(for: .milliseconds(20))
    #expect(calls == 2)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func sharedMediaSavingCleansInterruptedSavesOffMainActorWithBarrierAndLazySaver() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    let owner = try fixture.currentOwner()
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(
      fixture.base.appendingPathComponent("attachments"))
    let gatedSaves = fixture.base.appendingPathComponent("saves-gated", isDirectory: true)
    let staleDirectory = gatedSaves.appendingPathComponent("interrupted", isDirectory: true)
    let staleFile = staleDirectory.appendingPathComponent("stale.bin")
    try FileManager.default.createDirectory(at: staleDirectory, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: staleFile)

    let events = AssemblyEvents()
    let core = try ReadingAssemblyCore(
      persistence: fixture.persistence, service: fixture.service,
      root: fixture.base.appendingPathComponent("cache-media-saving"),
      preferences: fixture.environment.settings.preferences,
      options: ReadingAssemblyOptions(
        attachmentsRoot: dataRoot.url, dataRoot: dataRoot,
        configuration: fixture.environment.core.options.configuration,
        mediaSaveDirectory: gatedSaves,
        sharedAttachmentStore: fixture.environment.core.attachmentStore,
        sharedDurableReceipts: fixture.environment.core.durableReceipts),
      requestAssembly: fixture.environment.core.requestAssembly,
      constructed: events.record)

    let cleanupStarted = TestEvents<Bool>()
    let cleanupGate = TestSuspension()
    let seenBeforeDelete = Mutex<[String]>([])
    let resources = core.makeSharedMediaSaving { saves in
      cleanupStarted.send(isOnMainThread())
      try? await cleanupGate.wait()
      let entries = (try? FileManager.default.contentsOfDirectory(atPath: saves.path)) ?? []
      seenBeforeDelete.withLock { $0 = entries }
      try? FileManager.default.removeItem(at: saves)
    }

    // Cold start must not delete synchronously on MainActor or eagerly construct saver/adapters.
    #expect(FileManager.default.fileExists(atPath: staleFile.path))
    #expect(events.mediaSavingCount == 0)

    let ranOnMain = try await cleanupStarted.next()
    #expect(!ranOnMain)
    #expect(events.mediaSavingCount == 0)

    let saver = resources.saver
    _ = resources.saver
    #expect(events.mediaSavingCount == 1)

    let png = try #require(
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
      ))
    let video = Media(
      id: .remote("SYNTHETIC-barrier-video"), kind: .animatedGIF, previewURL: nil, alt: nil,
      width: nil, height: nil, durationMilliseconds: nil,
      variants: [
        .init(
          url: try #require(URL(string: "https://roost-synthetic.invalid/media/barrier.mp4")),
          contentType: "video/mp4", bitrate: nil)
      ], allowDownload: true)

    let pngValidated = TestEvents<Void>()
    let pngTask = Task {
      try await saver.preparePNG(
        png, owner: owner, validateSources: { pngValidated.send(()) })
    }
    let videoTask = Task { try await saver.prepare(video) }
    _ = try await pngValidated.next()
    await Task.yield()

    #expect(FileManager.default.fileExists(atPath: staleFile.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: gatedSaves.path) == ["interrupted"])

    cleanupGate.release()
    await resources.waitForStartupCleanup()
    let preparedPNG = try await pngTask.value
    let preparedVideo = try await videoTask.value
    defer {
      preparedPNG.close()
      preparedVideo.close()
    }

    #expect(seenBeforeDelete.withLock { $0 } == ["interrupted"])
    #expect(!FileManager.default.fileExists(atPath: staleFile.path))
    #expect(FileManager.default.fileExists(atPath: preparedPNG.url.path))
    #expect(try Data(contentsOf: preparedPNG.url) == png)
    #expect(FileManager.default.fileExists(atPath: preparedVideo.url.path))

    preparedPNG.close()
    preparedVideo.close()
    #expect(try FileManager.default.contentsOfDirectory(atPath: gatedSaves.path).isEmpty)

    try FileManager.default.createDirectory(at: staleDirectory, withIntermediateDirectories: true)
    try Data("stale-again".utf8).write(to: staleFile)
    let defaultResources = core.makeSharedMediaSaving()
    await defaultResources.waitForStartupCleanup()
    #expect(!FileManager.default.fileExists(atPath: staleFile.path))
    await core.cache.close()
  }

  private actor InitialBindCountingPreferenceStore: PreferenceStoring {
    private let base: PreferenceStore
    private var syncCounts: [AccountRef: Int] = [:]
    private var readCounts: [AccountRef: Int] = [:]

    init(base: PreferenceStore) { self.base = base }

    func synchronizeCount(for owner: AccountRef) -> Int { syncCounts[owner] ?? 0 }
    func readCount(for owner: AccountRef) -> Int { readCounts[owner] ?? 0 }

    func synchronize(_ owner: AccountRef) async {
      syncCounts[owner, default: 0] += 1
      await base.synchronize(owner)
    }

    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      if let owner { readCounts[owner, default: 0] += 1 }
      return try await base.read(scope, owner: owner)
    }

    func write(
      _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      try await base.write(value, key: key, scope: scope, owner: owner)
    }

    func apply(
      _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      try await base.apply(values, expected: expected, owner: owner)
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func bindInitialSnapshotSharesActiveAccountPreferenceReadOnceWithoutCachingLaterScopes()
    async throws
  {
    let countingBox = Mutex<InitialBindCountingPreferenceStore?>(nil)
    let fixture = try await AssemblyFixture.make(preferenceStore: { persistence in
      let store = InitialBindCountingPreferenceStore(
        base: PreferenceStore(persistence: persistence))
      countingBox.withLock { $0 = store }
      return store
    })
    defer { fixture.clean() }
    let counting = try #require(countingBox.withLock { $0 })
    let snapshot = try #require(fixture.service.current)
    let active = try #require(
      snapshot.accounts.first { $0.id == snapshot.activeAccount }?.reference)
    let other = try #require(snapshot.accounts.first { $0.id != active.id }?.reference)

    let rawStore = PreferenceStore(persistence: fixture.persistence)
    _ = try await rawStore.write(
      "latest", key: .homeSort, scope: .account(active.id), owner: active)
    _ = try await rawStore.write(
      "top", key: .communitySort, scope: .account(other.id), owner: other)

    fixture.environment.bindInitialSnapshot(snapshot)
    let rootPreferences = fixture.environment.core.preferences
    let activeScope = try #require(fixture.environment.scope(ifPresentFor: active))
    let otherScope = try #require(fixture.environment.scope(ifPresentFor: other))

    while rootPreferences.accountState == .loading
      || activeScope.settings.preferences.accountState == .loading
      || otherScope.settings.preferences.accountState == .loading
    {
      await Task.yield()
    }

    #expect(await counting.synchronizeCount(for: active) == 1)
    #expect(await counting.readCount(for: active) == 1)
    #expect(await counting.synchronizeCount(for: other) == 1)
    #expect(await counting.readCount(for: other) == 1)
    #expect(rootPreferences.homeSort(for: active) == .latest)
    #expect(activeScope.settings.preferences.homeSort(for: active) == .latest)
    #expect(otherScope.settings.preferences.communitySort(for: other) == .top)

    // Subsequent persisted changes are read freshly by any later scoped model (no long-lived cache).
    _ = try await rawStore.write(
      "ranked", key: .homeSort, scope: .account(active.id), owner: active)
    let laterScoped = rootPreferences.scoped(for: active)
    while laterScoped.accountState == .loading { await Task.yield() }
    #expect(await counting.readCount(for: active) == 2)
    #expect(laterScoped.homeSort(for: active) == .ranked)
  }
}
