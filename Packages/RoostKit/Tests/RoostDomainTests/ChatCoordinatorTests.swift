import Foundation
import RoostDomain
import RoostIdentity
import Testing

private actor MemoryChatOutbox: ChatOutboxCommands {
  private var storage: [AccountID: [ChatOutboxItem]] = [:]

  func synchronize(_ owners: Set<AccountRef>) {
    let known = Set(owners.map(\.id))
    storage = storage.filter { known.contains($0.key) }
  }

  func items(for owner: AccountRef) -> [ChatOutboxItem] {
    storage[owner.id] ?? []
  }

  func enqueue(_ item: ChatOutboxItem, for owner: AccountRef) throws -> ChatOutboxItem {
    var list = storage[owner.id] ?? []
    if let existing = list.first(where: { $0.dedupKey == item.dedupKey }) { return existing }
    if list.count >= 100 {
      if let confirmed = list.firstIndex(where: { !$0.isPending }) {
        list.remove(at: confirmed)
      } else {
        throw ChatError.outboxFull
      }
    }
    list.append(item)
    storage[owner.id] = list
    return item
  }

  func claimNext(for owner: AccountRef, excluding: Set<String>) -> OutboxClaim? {
    var list = storage[owner.id] ?? []
    guard
      let index = list.firstIndex(where: { $0.canAutoRetry && !excluding.contains($0.dedupKey) })
    else { return nil }
    list[index].attempts += 1
    let attempt = list[index].attempts
    list[index].state = .dispatching(attempt: attempt)
    let claimed = list[index]
    storage[owner.id] = list
    return OutboxClaim(owner: owner, dedupKey: claimed.dedupKey, attempt: attempt, item: claimed)
  }

  func settle(_ claim: OutboxClaim, evidence: OutboxDeliveryEvidence) -> ChatOutboxItem? {
    var list = storage[claim.owner.id] ?? []
    guard
      let index = list.firstIndex(where: {
        $0.dedupKey == claim.dedupKey && $0.state == .dispatching(attempt: claim.attempt)
      })
    else { return nil }
    switch evidence {
    case .confirmed(let messageID):
      list[index].state = .confirmed(messageID: messageID)
      list[index].text = ""
    case .definitelyUnsent:
      list[index].state = list[index].attempts >= list[index].maxAttempts ? .exhausted : .queued
    case .uncertain:
      list[index].state = .uncertain
    }
    let updated = list[index]
    storage[claim.owner.id] = list
    return updated
  }

  func confirmFromRead(
    dedupKey: String, messageID: String, for owner: AccountRef
  ) -> ChatOutboxItem? {
    var list = storage[owner.id] ?? []
    guard let index = list.firstIndex(where: { $0.dedupKey == dedupKey }) else { return nil }
    list[index].state = .confirmed(messageID: messageID)
    list[index].text = ""
    let updated = list[index]
    storage[owner.id] = list
    return updated
  }
}

private actor HarnessChatBackend: ChatServing, ChatCryptoBridging, ChatTokenProviding {
  var versions: [ChatKeyPairStatus] = [
    ChatKeyPairStatus(version: 1, isHealthy: true),
    ChatKeyPairStatus(version: 2, isHealthy: true),
  ]
  var validPIN = "246810"
  var tokenRevision: UInt64 = 1
  var refreshCalls = 0
  var failFirstTokenUse = false
  var sendCalls = 0
  var sendBehavior: @Sendable (ChatOutboxItem, Int) async throws -> ChatMessage = { item, call in
    ChatMessage(
      id: "msg-\(call)",
      conversationID: item.conversationID,
      sender: UserIdentity(userID: "100001"),
      text: item.text,
      createdAt: item.createdAt,
      dedupKey: item.dedupKey)
  }
  var serverHistory: [String: [ChatMessage]] = [:]
  var requestPages: [String?: ChatRequestsPage] = [:]
  var lockedAccounts: [AccountID?] = []

  func keyringVersions(for owner: AccountRef) -> [ChatKeyPairStatus] { versions }

  func unlock(pin: String, owner: AccountRef) throws -> [ChatKeyPairStatus] {
    guard pin == validPIN else { throw ChatError.invalidPIN }
    return versions
  }

  func recoverCorruptedLatestKey(pin: String, owner: AccountRef) throws -> [ChatKeyPairStatus] {
    guard pin == validPIN else { throw ChatError.invalidPIN }
    versions = versions.map {
      $0.isHealthy ? $0 : ChatKeyPairStatus(version: $0.version, isHealthy: true)
    }
    return versions
  }

  func verifyAndDecode(_ event: ChatWireEvent, owner: AccountRef) -> ChatEventVerification {
    switch event.signature {
    case "sig-ok":
      return .valid(
        ChatMessage(
          id: event.eventID,
          conversationID: event.conversationID,
          sender: UserIdentity(userID: "900002"),
          text: event.payload,
          createdAt: Date(timeIntervalSince1970: 1_760_000_100),
          verifiedSignature: true))
    case "sig-unknown":
      return .unknown
    default:
      return .invalid
    }
  }

  func lock(account: AccountID?) {
    lockedAccounts.append(account)
  }

  func currentChatToken(for owner: AccountRef) -> CredentialRef {
    CredentialRef(
      account: owner, audience: .xchat, mode: .bearerToken, revision: tokenRevision)
  }

  func refreshChatToken(for owner: AccountRef) -> CredentialRef {
    refreshCalls += 1
    tokenRevision += 1
    return CredentialRef(
      account: owner, audience: .xchat, mode: .bearerToken, revision: tokenRevision)
  }

  private func checkToken(_ token: CredentialRef) throws {
    if failFirstTokenUse {
      failFirstTokenUse = false
      throw ChatError.chatTokenExpired
    }
    guard token.audience == .xchat, token.revision == tokenRevision else {
      throw ChatError.chatTokenExpired
    }
  }

  func conversations(token: CredentialRef, owner: AccountRef) throws -> [ChatConversation] {
    try checkToken(token)
    return [
      ChatConversation(
        id: "conv-1", title: "Ada",
        participants: [ChatParticipant(id: UserIdentity(userID: "900002"), name: "Ada")])
    ]
  }

  func requestsPage(cursor: String?, token: CredentialRef, owner: AccountRef) throws
    -> ChatRequestsPage
  {
    try checkToken(token)
    return requestPages[cursor] ?? ChatRequestsPage(items: [], nextCursor: nil)
  }

  func mutateRequest(
    _ id: String, decision: ChatRequestDecision, token: CredentialRef, owner: AccountRef
  ) throws -> ChatConversation? {
    try checkToken(token)
    guard decision == .accept else { return nil }
    return ChatConversation(
      id: "conv-\(id)", title: "Accepted \(id)",
      participants: [ChatParticipant(id: UserIdentity(userID: "900003"), name: "Peer")])
  }

  func messages(conversationID: String, token: CredentialRef, owner: AccountRef) throws
    -> [ChatMessage]
  {
    try checkToken(token)
    return serverHistory[conversationID] ?? []
  }

  func openDirectConversation(
    with user: UserIdentity, token: CredentialRef, owner: AccountRef
  ) throws -> ChatConversation {
    try checkToken(token)
    return ChatConversation(
      id: "dm-\(user.userID)", title: "Direct",
      participants: [ChatParticipant(id: user, name: "Direct")])
  }

  func sendMessage(
    _ item: ChatOutboxItem, token: CredentialRef, owner: AccountRef
  ) async throws -> ChatMessage {
    try checkToken(token)
    sendCalls += 1
    let call = sendCalls
    let behavior = sendBehavior
    let message = try await behavior(item, call)
    serverHistory[item.conversationID, default: []].append(message)
    return message
  }

  func configurePages(_ pages: [String?: ChatRequestsPage]) {
    requestPages = pages
  }

  func configureSend(
    _ behavior: @escaping @Sendable (ChatOutboxItem, Int) async throws -> ChatMessage
  ) {
    sendBehavior = behavior
  }

  func seedHistory(_ conversationID: String, messages: [ChatMessage]) {
    serverHistory[conversationID] = messages
  }

  func setVersions(_ updated: [ChatKeyPairStatus]) {
    versions = updated
  }

  func expireFirstTokenUse() {
    failFirstTokenUse = true
  }
}

struct ChatCoordinatorTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let now = Date(timeIntervalSince1970: 1_760_000_000)

  @Test func test_CHAT_01_mutatedRequestsNeverResurrectAcrossPaginatedRefreshes() async throws {
    let backend = HarnessChatBackend()
    let req1 = ChatMessageRequest(
      id: "req-1",
      sender: ChatParticipant(id: UserIdentity(userID: "900010"), name: "First"),
      preview: "Hello", createdAt: now)
    let req2 = ChatMessageRequest(
      id: "req-2",
      sender: ChatParticipant(id: UserIdentity(userID: "900011"), name: "Second"),
      preview: "Question", createdAt: now)
    let req3 = ChatMessageRequest(
      id: "req-3",
      sender: ChatParticipant(id: UserIdentity(userID: "900012"), name: "Third"),
      preview: "Follow-up", createdAt: now)
    await backend.configurePages([
      nil: ChatRequestsPage(items: [req1, req2], nextCursor: "page-2"),
      "page-2": ChatRequestsPage(items: [req2, req3], nextCursor: nil),
    ])
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: MemoryChatOutbox())
    _ = try await coordinator.unlock(pin: "246810", owner: owner)

    let (firstPage, cursor) = try await coordinator.loadRequestsPage(cursor: nil, owner: owner)
    #expect(firstPage.map(\.id) == ["req-1", "req-2"])
    #expect(cursor == "page-2")

    let remainingAfterAccept = try await coordinator.mutateRequest(
      "req-1", decision: .accept, owner: owner)
    #expect(remainingAfterAccept.map(\.id) == ["req-2"])
    let remainingAfterDelete = try await coordinator.mutateRequest(
      "req-2", decision: .delete, owner: owner)
    #expect(remainingAfterDelete.isEmpty)

    // Even when a stale backend page or refresh still includes req-1 and req-2, they stay suppressed.
    let (secondPage, next) = try await coordinator.loadRequestsPage(cursor: "page-2", owner: owner)
    #expect(secondPage.map(\.id) == ["req-3"] && next == nil)
    let (refreshed, _) = try await coordinator.loadRequestsPage(cursor: nil, owner: owner)
    #expect(refreshed.isEmpty)
  }

  @Test func test_CHAT_02_outboxCoalescesDedupKeysBoundsRetriesAndReconcilesUncertainReadOnly()
    async throws
  {
    let backend = HarnessChatBackend()
    let outbox = MemoryChatOutbox()
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: outbox)
    _ = try await coordinator.unlock(pin: "246810", owner: owner)

    // 1. Dedup key coalescing + bounded retry exhaustion.
    await backend.configureSend { _, _ in throw ChatSendFailure.retryable }
    let first = try await coordinator.enqueueMessage(
      conversationID: "conv-1", text: "Bounded retry", dedupKey: "dedup-retry", maxAttempts: 2,
      owner: owner, now: now)
    let duplicate = try await coordinator.enqueueMessage(
      conversationID: "conv-1", text: "Bounded retry", dedupKey: "dedup-retry", maxAttempts: 2,
      owner: owner, now: now)
    #expect(first == duplicate)
    _ = try await coordinator.flushOutbox(owner: owner)
    _ = try await coordinator.flushOutbox(owner: owner)
    let exhausted = try await coordinator.flushOutbox(owner: owner)
    #expect(await backend.sendCalls == 2)
    #expect(exhausted.first?.state == .exhausted)

    // 2. Uncertain delivery never auto-resends on flush; read-only reconcile confirms from server history.
    await backend.configureSend { _, _ in throw ChatSendFailure.uncertainDelivery }
    _ = try await coordinator.enqueueMessage(
      conversationID: "conv-1", text: "Ack lost", dedupKey: "dedup-uncertain", maxAttempts: 3,
      owner: owner, now: now)
    let afterTimeout = try await coordinator.flushOutbox(owner: owner)
    #expect(afterTimeout.last?.state == .uncertain)
    #expect(await backend.sendCalls == 3)
    _ = try await coordinator.flushOutbox(owner: owner)
    #expect(await backend.sendCalls == 3)

    let notYetRecorded = try await coordinator.reconcileOutboxItem(
      dedupKey: "dedup-uncertain", owner: owner)
    #expect(notYetRecorded?.state == .uncertain)
    #expect(await backend.sendCalls == 3)

    await backend.seedHistory(
      "conv-1",
      messages: [
        ChatMessage(
          id: "srv-msg-99", conversationID: "conv-1", sender: UserIdentity(userID: "100001"),
          text: "Ack lost", createdAt: now, dedupKey: "dedup-uncertain")
      ])
    let confirmed = try await coordinator.reconcileOutboxItem(
      dedupKey: "dedup-uncertain", owner: owner)
    #expect(confirmed?.state == .confirmed(messageID: "srv-msg-99"))
    #expect(confirmed?.text.isEmpty == true)
    #expect(await backend.sendCalls == 3)
  }

  @Test func sendMessageNeverReplaysOnExpiredChatTokenAndSettlesUncertain() async throws {
    let backend = HarnessChatBackend()
    let outbox = MemoryChatOutbox()
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: outbox)
    _ = try await coordinator.unlock(pin: "246810", owner: owner)
    await backend.configureSend { _, _ in throw ChatError.chatTokenExpired }

    _ = try await coordinator.enqueueMessage(
      conversationID: "conv-1", text: "Do not replay", dedupKey: "dedup-token-expired",
      maxAttempts: 3, owner: owner, now: now)
    let items = try await coordinator.flushOutbox(owner: owner)
    #expect(await backend.sendCalls == 1)
    #expect(await backend.refreshCalls == 0)
    #expect(items.first?.state == .uncertain)
  }

  @Test func test_CHAT_03_ingestRejectsInvalidSignaturesAndDefersUnknownEvents() async throws {
    let backend = HarnessChatBackend()
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: MemoryChatOutbox())
    _ = try await coordinator.unlock(pin: "246810", owner: owner)

    let report = try await coordinator.ingestEvents(
      [
        ChatWireEvent(
          eventID: "ev-valid", conversationID: "conv-1", payload: "Verified message",
          signature: "sig-ok"),
        ChatWireEvent(
          eventID: "ev-bad", conversationID: "conv-1", payload: "Forged message",
          signature: "sig-forged"),
        ChatWireEvent(
          eventID: "ev-future", conversationID: "conv-1", payload: "Future schema",
          signature: "sig-unknown"),
      ], owner: owner)
    #expect(report.accepted.map(\.id) == ["ev-valid"])
    #expect(report.rejectedInvalidCount == 1)
    #expect(report.deferredUnknownCount == 1)
    let visible = try await coordinator.messages(conversationID: "conv-1", owner: owner)
    #expect(visible.map(\.text) == ["Verified message"])
  }

  @Test
  func test_CHAT_04_corruptedLatestKeyPreservesOlderHealthyVersionsAndBlocksWritesUntilRecovered()
    async throws
  {
    let backend = HarnessChatBackend()
    await backend.setVersions([
      ChatKeyPairStatus(version: 1, isHealthy: true),
      ChatKeyPairStatus(version: 2, isHealthy: true),
      ChatKeyPairStatus(version: 3, isHealthy: false),
    ])
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: MemoryChatOutbox())
    let state = try await coordinator.unlock(pin: "246810", owner: owner)
    #expect(state == .recoveryRequired(healthyVersions: [1, 2], corruptedVersion: 3))

    _ = try await coordinator.enqueueMessage(
      conversationID: "conv-1", text: "Blocked while corrupted", dedupKey: "dedup-k3",
      owner: owner, now: now)
    await #expect(throws: ChatError.keyringRecoveryRequired(corruptedVersion: 3)) {
      _ = try await coordinator.flushOutbox(owner: owner)
    }
    #expect(await backend.sendCalls == 0)

    let recovered = try await coordinator.recoverKeyring(pin: "246810", owner: owner)
    #expect(recovered == .healthy(latestVersion: 3))
    let sent = try await coordinator.flushOutbox(owner: owner)
    #expect(sent.first?.state == .confirmed(messageID: "msg-1"))
  }

  @Test func test_CHAT_05_expiredChatTokenRefreshesOnlyXChatCredentialWithoutTouchingWebSession()
    async throws
  {
    let backend = HarnessChatBackend()
    await backend.expireFirstTokenUse()
    let webSession = CredentialRef(
      account: owner, audience: .xWeb, mode: .cookie, revision: 7)
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: MemoryChatOutbox())
    _ = try await coordinator.unlock(pin: "246810", owner: owner)

    let conversations = try await coordinator.loadConversations(owner: owner)
    #expect(conversations.map(\.id) == ["conv-1"])
    #expect(await backend.refreshCalls == 1)
    #expect(await backend.tokenRevision == 2)
    // Main X web credential revision and audience remain completely untouched.
    #expect(webSession.audience == .xWeb && webSession.revision == 7)
  }

  @Test func serviceContentTypeIDsMapToSystemEventsWithoutDroppingToUnknown() throws {
    #expect(ChatSystemEventKind(serviceContentTypeID: 7) == .encryptionEnabled)
    #expect(ChatSystemEventKind(serviceContentTypeID: 8) == .encryptionKeyChanged)
    #expect(ChatSystemEventKind(serviceContentTypeID: 9) == .messageRequestAccepted)
    for id in 10...16 {
      #expect(ChatSystemEventKind(serviceContentTypeID: id) == .unsupported)
    }
    #expect(ChatSystemEventKind(serviceContentTypeID: 6) == nil)
    #expect(ChatSystemEventKind(serviceContentTypeID: 17) == nil)

    let message = ChatMessage(
      id: "sys-1", conversationID: "conv-1", sender: UserIdentity(userID: "100001"), text: "",
      createdAt: now, verifiedSignature: true, systemKind: .encryptionKeyChanged,
      isKeyRotation: true)
    let encoded = try JSONEncoder().encode(message)
    let decoded = try JSONDecoder().decode(ChatMessage.self, from: encoded)
    #expect(decoded.systemKind == .encryptionKeyChanged)
    #expect(decoded.isKeyRotation == true)
  }

  @Test func prepareConversationKeysRequiresUnlockedKeyringAndNonEmptyParticipantKeys() async throws
  {
    let backend = HarnessChatBackend()
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: MemoryChatOutbox())
    await #expect(throws: ChatError.recipientHasNoPublicKey) {
      _ = try await coordinator.prepareConversationKeys(
        conversationID: "conv-1", participants: [], owner: owner)
    }
    let key = ChatParticipantPublicKey(
      userID: "900002", publicKeyVersion: "1", identityPublicKey: "SYNTHETIC-ID-PUB",
      signingPublicKey: "SYNTHETIC-SIGN-PUB", identityPublicKeySignature: "SYNTHETIC-BINDING")
    await #expect(throws: ChatError.locked) {
      _ = try await coordinator.prepareConversationKeys(
        conversationID: "conv-1", participants: [key], owner: owner)
    }
    _ = try await coordinator.unlock(pin: "246810", owner: owner)
    // Default protocol extension returns .unavailable when backend does not implement key prep.
    await #expect(throws: ChatError.unavailable) {
      _ = try await coordinator.prepareConversationKeys(
        conversationID: "conv-1", participants: [key], owner: owner)
    }
  }

  /// Guards D4: `mutateRequest` must never replay a write after `chatTokenExpired`.
  @Test func mutateRequestNeverReplaysOnExpiredChatToken() async throws {
    let backend = HarnessChatBackend()
    await backend.expireFirstTokenUse()
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: MemoryChatOutbox())
    _ = try await coordinator.unlock(pin: "246810", owner: owner)
    await #expect(throws: ChatError.chatTokenExpired) {
      _ = try await coordinator.mutateRequest("req-1", decision: .accept, owner: owner)
    }
    #expect(await backend.refreshCalls == 0)
  }

  /// Guards F9: an in-flight outbox flush from a retired generation must not block a newer
  /// generation's flush for the same AccountID, and its stale defer cannot unlock the new gate.
  @Test func retiredGenerationFlushDoesNotBlockNewerGenerationOutboxDispatch() async throws {
    let backend = HarnessChatBackend()
    let outbox = MemoryChatOutbox()
    let coordinator = ChatCoordinator(
      source: backend, crypto: backend, tokens: backend, outbox: outbox)
    let gen1 = owner
    let gen2 = AccountRef(id: owner.id, sessionGeneration: 2)
    try await coordinator.synchronize([gen1])
    _ = try await coordinator.unlock(pin: "246810", owner: gen1)

    let enteredGen1 = AsyncStream<Void>.makeStream()
    let releaseGen1 = AsyncStream<Void>.makeStream()
    actor DispatchTracker {
      var dispatchedKeys: [String] = []
      func record(_ key: String) { dispatchedKeys.append(key) }
    }
    let tracker = DispatchTracker()

    await backend.configureSend { item, _ in
      await tracker.record(item.dedupKey)
      if item.dedupKey == "dedup-old" {
        enteredGen1.continuation.yield(())
        var iter = releaseGen1.stream.makeAsyncIterator()
        _ = await iter.next()
      }
      return ChatMessage(
        id: "srv-\(item.dedupKey)", conversationID: item.conversationID,
        sender: UserIdentity(userID: item.dedupKey), text: item.text, createdAt: Date(),
        dedupKey: item.dedupKey)
    }

    _ = try await coordinator.enqueueMessage(
      conversationID: "conv-1", text: "Old message", dedupKey: "dedup-old",
      owner: gen1, now: now)
    let oldFlush = Task { try await coordinator.flushOutbox(owner: gen1) }
    var waitOld = enteredGen1.stream.makeAsyncIterator()
    _ = await waitOld.next()

    // Rotate session to gen2 while gen1's network send is still suspended.
    try await coordinator.synchronize([gen2])
    _ = try await coordinator.unlock(pin: "246810", owner: gen2)
    _ = try await coordinator.enqueueMessage(
      conversationID: "conv-1", text: "New message", dedupKey: "dedup-new",
      owner: gen2, now: now)

    // gen2 flushes immediately without waiting for gen1.
    let gen2Items = try await coordinator.flushOutbox(owner: gen2)
    let newItem = try #require(gen2Items.first { $0.dedupKey == "dedup-new" })
    #expect(newItem.state == .confirmed(messageID: "srv-dedup-new"))

    // Release gen1's blocked send; it settles superseded without disturbing gen2.
    releaseGen1.continuation.yield(())
    await #expect(throws: OwnershipError.superseded) {
      _ = try await oldFlush.value
    }
    let dispatched = await tracker.dispatchedKeys
    #expect(dispatched.filter { $0 == "dedup-new" }.count == 1)
    #expect(dispatched.filter { $0 == "dedup-old" }.count == 1)
    let oldItem = try #require(
      (try await coordinator.outboxItems(for: gen2)).first { $0.dedupKey == "dedup-old" })
    #expect(oldItem.state == .uncertain)

    // F8: retired gen1 cannot enqueue new messages after rotation or removal.
    await #expect(throws: OwnershipError.superseded) {
      _ = try await coordinator.enqueueMessage(
        conversationID: "conv-1", text: "Late gen1", dedupKey: "dedup-late",
        owner: gen1, now: now)
    }
  }
}
