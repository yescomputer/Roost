public import Foundation
public import RoostIdentity

public enum ChatError: Error, Sendable, Equatable {
  case unavailable
  case locked
  case invalidPIN
  case keyringRecoveryRequired(corruptedVersion: Int)
  case chatTokenExpired
  case recipientHasNoPublicKey
  case keyBindingMismatch
  case emptyMessage
  case duplicateInFlight
  case uncertainDelivery
  case retryExhausted
  case corruptJournal
  case outboxFull
  case messageTooLarge
}

/// Service-content control events embedded in XChat timelines (union IDs 7–16).
/// Explicitly modeled so a patched offline bridge preserves them instead of dropping them to unknown.
public enum ChatSystemEventKind: String, Sendable, Equatable, Codable {
  case encryptionEnabled
  case encryptionKeyChanged
  case messageRequestAccepted
  case unsupported

  /// Maps known XChat service-content union type IDs (7–16) without fabricating unknown IDs.
  public init?(serviceContentTypeID: Int) {
    switch serviceContentTypeID {
    case 7: self = .encryptionEnabled
    case 8: self = .encryptionKeyChanged
    case 9: self = .messageRequestAccepted
    case 10...16: self = .unsupported
    default: return nil
    }
  }
}

/// Public identity and signing key material verified before deriving a conversation key proposal.
public struct ChatParticipantPublicKey: Sendable, Equatable, Codable {
  public let userID: String
  public let publicKeyVersion: String
  public let identityPublicKey: String
  public let signingPublicKey: String
  public let identityPublicKeySignature: String

  public init(
    userID: String, publicKeyVersion: String, identityPublicKey: String, signingPublicKey: String,
    identityPublicKeySignature: String
  ) {
    self.userID = userID
    self.publicKeyVersion = publicKeyVersion
    self.identityPublicKey = identityPublicKey
    self.signingPublicKey = signingPublicKey
    self.identityPublicKeySignature = identityPublicKeySignature
  }
}

/// Wire-ready conversation key initialization or rotation payload; carries no raw private key bytes.
public struct ChatConversationKeyProposal: Sendable, Equatable, Codable {
  public struct ParticipantKey: Sendable, Equatable, Codable {
    public let userID: String
    public let encryptedConversationKey: String
    public let publicKeyVersion: String

    public init(userID: String, encryptedConversationKey: String, publicKeyVersion: String) {
      self.userID = userID
      self.encryptedConversationKey = encryptedConversationKey
      self.publicKeyVersion = publicKeyVersion
    }
  }

  public struct ActionSignature: Sendable, Equatable, Codable {
    public let messageID: String
    public let encodedMessageEventDetail: String
    public let signature: String
    public let signatureVersion: String
    public let publicKeyVersion: String

    public init(
      messageID: String, encodedMessageEventDetail: String, signature: String,
      signatureVersion: String, publicKeyVersion: String
    ) {
      self.messageID = messageID
      self.encodedMessageEventDetail = encodedMessageEventDetail
      self.signature = signature
      self.signatureVersion = signatureVersion
      self.publicKeyVersion = publicKeyVersion
    }
  }

  public let conversationID: String
  public let conversationKeyVersion: String
  public let participantKeys: [ParticipantKey]
  public let actionSignatures: [ActionSignature]

  public init(
    conversationID: String, conversationKeyVersion: String, participantKeys: [ParticipantKey],
    actionSignatures: [ActionSignature]
  ) {
    self.conversationID = conversationID
    self.conversationKeyVersion = conversationKeyVersion
    self.participantKeys = participantKeys
    self.actionSignatures = actionSignatures
  }
}

public enum ChatSendFailure: Error, Sendable, Equatable {
  case retryable
  case uncertainDelivery
}

public struct ChatParticipant: Sendable, Equatable, Codable, Identifiable {
  public let id: UserIdentity
  public let name: String
  public let username: String?
  public let avatarURL: URL?

  public init(id: UserIdentity, name: String, username: String? = nil, avatarURL: URL? = nil) {
    self.id = id
    self.name = name
    self.username = username
    self.avatarURL = avatarURL
  }
}

public struct ChatMessage: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let conversationID: String
  public let sender: UserIdentity
  public let text: String
  public let createdAt: Date
  public let dedupKey: String?
  public let verifiedSignature: Bool
  public let systemKind: ChatSystemEventKind?
  public let isKeyRotation: Bool

  public init(
    id: String, conversationID: String, sender: UserIdentity, text: String, createdAt: Date,
    dedupKey: String? = nil, verifiedSignature: Bool = true,
    systemKind: ChatSystemEventKind? = nil, isKeyRotation: Bool = false
  ) {
    self.id = id
    self.conversationID = conversationID
    self.sender = sender
    self.text = text
    self.createdAt = createdAt
    self.dedupKey = dedupKey
    self.verifiedSignature = verifiedSignature
    self.systemKind = systemKind
    self.isKeyRotation = isKeyRotation
  }

  private enum CodingKeys: String, CodingKey {
    case id, conversationID, sender, text, createdAt, dedupKey, verifiedSignature, systemKind
    case isKeyRotation
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    conversationID = try container.decode(String.self, forKey: .conversationID)
    sender = try container.decode(UserIdentity.self, forKey: .sender)
    text = try container.decode(String.self, forKey: .text)
    createdAt = try container.decode(Date.self, forKey: .createdAt)
    dedupKey = try container.decodeIfPresent(String.self, forKey: .dedupKey)
    verifiedSignature = try container.decodeIfPresent(Bool.self, forKey: .verifiedSignature) ?? true
    systemKind = try container.decodeIfPresent(ChatSystemEventKind.self, forKey: .systemKind)
    isKeyRotation = try container.decodeIfPresent(Bool.self, forKey: .isKeyRotation) ?? false
  }
}

public struct ChatConversation: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let title: String
  public let participants: [ChatParticipant]
  public let lastMessagePreview: String?
  public let updatedAt: Date?
  public let unreadCount: Int
  public let isEncrypted: Bool

  public init(
    id: String, title: String, participants: [ChatParticipant],
    lastMessagePreview: String? = nil, updatedAt: Date? = nil, unreadCount: Int = 0,
    isEncrypted: Bool = true
  ) {
    self.id = id
    self.title = title
    self.participants = participants
    self.lastMessagePreview = lastMessagePreview
    self.updatedAt = updatedAt
    self.unreadCount = unreadCount
    self.isEncrypted = isEncrypted
  }
}

public struct ChatMessageRequest: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let sender: ChatParticipant
  public let preview: String
  public let createdAt: Date

  public init(id: String, sender: ChatParticipant, preview: String, createdAt: Date) {
    self.id = id
    self.sender = sender
    self.preview = preview
    self.createdAt = createdAt
  }
}

public enum ChatRequestDecision: String, Sendable, Equatable, Codable {
  case accept
  case delete
}

public struct ChatRequestsPage: Sendable, Equatable {
  public let items: [ChatMessageRequest]
  public let nextCursor: String?

  public init(items: [ChatMessageRequest], nextCursor: String?) {
    self.items = items
    self.nextCursor = nextCursor
  }
}

public enum ChatOutboxState: Sendable, Equatable, Codable {
  case queued
  case dispatching(attempt: Int)
  case uncertain
  case exhausted
  case confirmed(messageID: String)
}

public struct ChatOutboxItem: Sendable, Equatable, Codable, Identifiable {
  public var id: String { dedupKey }
  public let dedupKey: String
  public let conversationID: String
  public var text: String
  public let createdAt: Date
  public var attempts: Int
  public let maxAttempts: Int
  public var state: ChatOutboxState

  public init(
    dedupKey: String, conversationID: String, text: String, createdAt: Date = Date(),
    attempts: Int = 0, maxAttempts: Int = 3, state: ChatOutboxState = .queued
  ) {
    self.dedupKey = dedupKey
    self.conversationID = conversationID
    self.text = text
    self.createdAt = createdAt
    self.attempts = attempts
    self.maxAttempts = max(1, maxAttempts)
    self.state = state
  }

  public var canAutoRetry: Bool {
    state == .queued && attempts < maxAttempts
  }

  public var isPending: Bool {
    if case .confirmed = state { return false }
    return true
  }
}

public struct OutboxClaim: Sendable, Equatable {
  public let owner: AccountRef
  public let dedupKey: String
  public let attempt: Int
  public let item: ChatOutboxItem

  public init(owner: AccountRef, dedupKey: String, attempt: Int, item: ChatOutboxItem) {
    self.owner = owner
    self.dedupKey = dedupKey
    self.attempt = attempt
    self.item = item
  }
}

public enum OutboxDeliveryEvidence: Sendable, Equatable {
  case confirmed(messageID: String)
  /// Proven undelivered before remote acceptance; safe to return to `.queued` or `.exhausted`.
  case definitelyUnsent
  /// Outcome unknown; requires read-only reconciliation and must never auto-retry.
  case uncertain
}

public struct ChatKeyPairStatus: Sendable, Equatable, Codable {
  public let version: Int
  public let isHealthy: Bool

  public init(version: Int, isHealthy: Bool) {
    self.version = version
    self.isHealthy = isHealthy
  }
}

public enum ChatKeyringState: Sendable, Equatable {
  case locked
  case healthy(latestVersion: Int)
  /// Older healthy keys remain available for decrypting history while the corrupted latest key
  /// awaits controlled recovery; the keyring is never silently wiped.
  case recoveryRequired(healthyVersions: [Int], corruptedVersion: Int)
  case unavailable
}

public struct ChatWireEvent: Sendable, Equatable, Codable {
  public let eventID: String
  public let conversationID: String
  public let payload: String
  public let signature: String?

  public init(eventID: String, conversationID: String, payload: String, signature: String?) {
    self.eventID = eventID
    self.conversationID = conversationID
    self.payload = payload
    self.signature = signature
  }
}

public enum ChatEventVerification: Sendable, Equatable {
  case valid(ChatMessage)
  case invalid
  case unknown
}

public struct ChatIngestReport: Sendable, Equatable {
  public let accepted: [ChatMessage]
  public let rejectedInvalidCount: Int
  public let deferredUnknownCount: Int

  public init(accepted: [ChatMessage], rejectedInvalidCount: Int, deferredUnknownCount: Int) {
    self.accepted = accepted
    self.rejectedInvalidCount = rejectedInvalidCount
    self.deferredUnknownCount = deferredUnknownCount
  }
}

public protocol ChatCryptoBridging: Sendable {
  func keyringVersions(for owner: AccountRef) async throws -> [ChatKeyPairStatus]
  func unlock(pin: String, owner: AccountRef) async throws -> [ChatKeyPairStatus]
  func recoverCorruptedLatestKey(pin: String, owner: AccountRef) async throws
    -> [ChatKeyPairStatus]
  func verifyAndDecode(_ event: ChatWireEvent, owner: AccountRef) async throws
    -> ChatEventVerification
  func prepareConversationKeys(
    conversationID: String, participants: [ChatParticipantPublicKey], owner: AccountRef
  ) async throws -> ChatConversationKeyProposal
  func lock(account: AccountID?) async
}

extension ChatCryptoBridging {
  public func prepareConversationKeys(
    conversationID: String, participants: [ChatParticipantPublicKey], owner: AccountRef
  ) async throws -> ChatConversationKeyProposal {
    throw ChatError.unavailable
  }
}

public protocol ChatTokenProviding: Sendable {
  func currentChatToken(for owner: AccountRef) async throws -> CredentialRef
  func refreshChatToken(for owner: AccountRef) async throws -> CredentialRef
}

/// Atomic per-account outbox commands. Storage enforces dedup coalescing, capacity (100 items,
/// evicting only `.confirmed` entries and rejecting when full of pending items), serialized byte
/// budget (`<= 262_144` bytes before write), persistent `.dispatching(attempt:)` claims prior to
/// remote sends, exact `(owner, dedupKey, attempt)` settlement, and clearing plaintext `text` on
/// `.confirmed`.
public protocol ChatOutboxCommands: Sendable {
  func synchronize(_ owners: Set<AccountRef>) async throws
  func items(for owner: AccountRef) async throws -> [ChatOutboxItem]
  func enqueue(_ item: ChatOutboxItem, for owner: AccountRef) async throws -> ChatOutboxItem
  func claimNext(for owner: AccountRef, excluding: Set<String>) async throws -> OutboxClaim?
  @discardableResult
  func settle(_ claim: OutboxClaim, evidence: OutboxDeliveryEvidence) async throws
    -> ChatOutboxItem?
  @discardableResult
  func confirmFromRead(dedupKey: String, messageID: String, for owner: AccountRef) async throws
    -> ChatOutboxItem?
}

extension ChatOutboxCommands {
  public func claimNext(for owner: AccountRef) async throws -> OutboxClaim? {
    try await claimNext(for: owner, excluding: [])
  }
}

public protocol ChatServing: Sendable {
  func conversations(token: CredentialRef, owner: AccountRef) async throws -> [ChatConversation]
  func requestsPage(cursor: String?, token: CredentialRef, owner: AccountRef) async throws
    -> ChatRequestsPage
  func mutateRequest(
    _ id: String, decision: ChatRequestDecision, token: CredentialRef, owner: AccountRef
  ) async throws -> ChatConversation?
  func messages(conversationID: String, token: CredentialRef, owner: AccountRef) async throws
    -> [ChatMessage]
  func openDirectConversation(
    with user: UserIdentity, token: CredentialRef, owner: AccountRef
  ) async throws -> ChatConversation
  func sendMessage(
    _ item: ChatOutboxItem, token: CredentialRef, owner: AccountRef
  ) async throws -> ChatMessage
}

/// Account-scoped coordinator for direct messages and XChat conversations.
/// Enforces separate `.xchat` token repair (CHAT-05), keyring health checks (CHAT-04),
/// strict event signature verification (CHAT-03), bounded persistent outbox retries (CHAT-02),
/// and non-resurrection of mutated message requests across paginated refreshes (CHAT-01).
public actor ChatCoordinator {
  private struct RequestMutation {
    let decision: ChatRequestDecision
    let order: UInt64
  }

  private let source: (any ChatServing)?
  private let crypto: (any ChatCryptoBridging)?
  private let tokens: (any ChatTokenProviding)?
  private let outbox: any ChatOutboxCommands
  private var generations: [AccountID: UInt64] = [:]
  private var retiredGenerations: [AccountID: UInt64] = [:]
  private var unlockedOwners: Set<AccountRef> = []
  private var globalLockEpoch: UInt64 = 0
  private var accountLockEpochs: [AccountID: UInt64] = [:]
  private var flushingOutbox: [AccountRef: UUID] = [:]
  private var order: UInt64 = 0
  private var requestMutations: [AccountID: [String: RequestMutation]] = [:]
  private var cachedConversations: [AccountID: [ChatConversation]] = [:]
  private var cachedRequests: [AccountID: [ChatMessageRequest]] = [:]
  private var cachedMessages: [AccountID: [String: [ChatMessage]]] = [:]

  public init(
    source: (any ChatServing)?,
    crypto: (any ChatCryptoBridging)?,
    tokens: (any ChatTokenProviding)?,
    outbox: any ChatOutboxCommands
  ) {
    self.source = source
    self.crypto = crypto
    self.tokens = tokens
    self.outbox = outbox
  }

  public var isAvailable: Bool { source != nil && crypto != nil && tokens != nil }

  public func synchronize(_ owners: Set<AccountRef>) async throws {
    let activeIDs = Set(owners.map(\.id))
    for owner in owners {
      if let previous = generations[owner.id], previous != owner.sessionGeneration {
        clearAccountMemory(owner.id)
        await crypto?.lock(account: owner.id)
      }
      generations[owner.id] = max(generations[owner.id] ?? 0, owner.sessionGeneration)
    }
    for removed in Set(generations.keys).subtracting(activeIDs) {
      if let prev = generations.removeValue(forKey: removed) {
        retiredGenerations[removed] = max(retiredGenerations[removed] ?? 0, prev)
      }
      clearAccountMemory(removed)
      await crypto?.lock(account: removed)
    }
    unlockedOwners = unlockedOwners.intersection(owners)
    try await outbox.synchronize(owners)
  }

  public func lockMemory(account: AccountID? = nil) async {
    if let account {
      accountLockEpochs[account, default: 0] &+= 1
      unlockedOwners = unlockedOwners.filter { $0.id != account }
      cachedMessages.removeValue(forKey: account)
      cachedConversations.removeValue(forKey: account)
      cachedRequests.removeValue(forKey: account)
      await crypto?.lock(account: account)
    } else {
      globalLockEpoch &+= 1
      unlockedOwners.removeAll()
      cachedMessages.removeAll()
      cachedConversations.removeAll()
      cachedRequests.removeAll()
      await crypto?.lock(account: nil)
    }
  }

  private func lockStamp(for account: AccountID) -> (UInt64, UInt64) {
    (globalLockEpoch, accountLockEpochs[account, default: 0])
  }

  private func validateLockStamp(_ stamp: (UInt64, UInt64), account: AccountID) throws {
    guard lockStamp(for: account) == stamp else { throw ChatError.locked }
  }

  public static func evaluateKeyring(_ versions: [ChatKeyPairStatus]) -> ChatKeyringState {
    guard !versions.isEmpty else { return .unavailable }
    let sorted = versions.sorted { $0.version < $1.version }
    guard let latest = sorted.last else { return .unavailable }
    if latest.isHealthy {
      return .healthy(latestVersion: latest.version)
    }
    let healthyOlder = sorted.dropLast().filter(\.isHealthy).map(\.version)
    return .recoveryRequired(healthyVersions: healthyOlder, corruptedVersion: latest.version)
  }

  public func keyringState(for owner: AccountRef) async throws -> ChatKeyringState {
    try validateOwner(owner)
    guard let crypto else { return .unavailable }
    guard unlockedOwners.contains(owner) else { return .locked }
    let versions = try await crypto.keyringVersions(for: owner)
    try validateOwner(owner)
    return Self.evaluateKeyring(versions)
  }

  public func unlock(pin: String, owner: AccountRef) async throws -> ChatKeyringState {
    try validateOwner(owner)
    guard let crypto else { throw ChatError.unavailable }
    let stamp = lockStamp(for: owner.id)
    let versions = try await crypto.unlock(pin: pin, owner: owner)
    try validateOwner(owner)
    try validateLockStamp(stamp, account: owner.id)
    unlockedOwners.insert(owner)
    return Self.evaluateKeyring(versions)
  }

  public func recoverKeyring(pin: String, owner: AccountRef) async throws -> ChatKeyringState {
    try validateOwner(owner)
    guard let crypto else { throw ChatError.unavailable }
    let stamp = lockStamp(for: owner.id)
    let versions = try await crypto.recoverCorruptedLatestKey(pin: pin, owner: owner)
    try validateOwner(owner)
    try validateLockStamp(stamp, account: owner.id)
    unlockedOwners.insert(owner)
    return Self.evaluateKeyring(versions)
  }

  /// Prepares an encrypted conversation key initialization or rotation payload after verifying
  /// participant key bindings. Requires an unlocked keyring for the owning account.
  public func prepareConversationKeys(
    conversationID: String, participants: [ChatParticipantPublicKey], owner: AccountRef
  ) async throws -> ChatConversationKeyProposal {
    try validateOwner(owner)
    guard !conversationID.isEmpty else { throw ChatError.unavailable }
    guard !participants.isEmpty else { throw ChatError.recipientHasNoPublicKey }
    guard let crypto else { throw ChatError.unavailable }
    guard unlockedOwners.contains(owner) else { throw ChatError.locked }
    let proposal = try await crypto.prepareConversationKeys(
      conversationID: conversationID, participants: participants, owner: owner)
    try validateOwner(owner)
    return proposal
  }

  public func loadConversations(owner: AccountRef) async throws -> [ChatConversation] {
    let stamp = lockStamp(for: owner.id)
    let items = try await withChatToken(owner: owner, retryOnExpiredToken: true) { source, token in
      try await source.conversations(token: token, owner: owner)
    }
    try validateLockStamp(stamp, account: owner.id)
    cachedConversations[owner.id] = items
    return items
  }

  public func openDirectConversation(with user: UserIdentity, owner: AccountRef) async throws
    -> ChatConversation
  {
    let conversation = try await withChatToken(owner: owner, retryOnExpiredToken: true) {
      source, token in
      try await source.openDirectConversation(with: user, token: token, owner: owner)
    }
    var list = cachedConversations[owner.id] ?? []
    if !list.contains(where: { $0.id == conversation.id }) {
      list.insert(conversation, at: 0)
      cachedConversations[owner.id] = list
    }
    return conversation
  }

  public func loadRequestsPage(cursor: String?, owner: AccountRef) async throws
    -> ([ChatMessageRequest], String?)
  {
    try validateOwner(owner)
    _ = nextOrder()
    let page = try await withChatToken(owner: owner, retryOnExpiredToken: true) { source, token in
      try await source.requestsPage(cursor: cursor, token: token, owner: owner)
    }
    let mutated = requestMutations[owner.id] ?? [:]
    let filtered = page.items.filter { mutated[$0.id] == nil }
    var merged =
      cursor == nil ? [] : (cachedRequests[owner.id] ?? []).filter { mutated[$0.id] == nil }
    for item in filtered where !merged.contains(where: { $0.id == item.id }) {
      merged.append(item)
    }
    cachedRequests[owner.id] = merged
    return (merged, page.nextCursor)
  }

  public func mutateRequest(
    _ id: String, decision: ChatRequestDecision, owner: AccountRef
  ) async throws -> [ChatMessageRequest] {
    try validateOwner(owner)
    let stamp = nextOrder()
    requestMutations[owner.id, default: [:]][id] = RequestMutation(decision: decision, order: stamp)
    cachedRequests[owner.id]?.removeAll { $0.id == id }
    do {
      let accepted = try await withChatToken(owner: owner, retryOnExpiredToken: false) {
        source, token in
        try await source.mutateRequest(id, decision: decision, token: token, owner: owner)
      }
      if let accepted {
        var conversations = cachedConversations[owner.id] ?? []
        conversations.removeAll { $0.id == accepted.id }
        conversations.insert(accepted, at: 0)
        cachedConversations[owner.id] = conversations
      }
      return cachedRequests[owner.id] ?? []
    } catch {
      requestMutations[owner.id]?.removeValue(forKey: id)
      throw error
    }
  }

  public func loadMessages(conversationID: String, owner: AccountRef) async throws -> [ChatMessage]
  {
    let stamp = lockStamp(for: owner.id)
    let loaded = try await withChatToken(owner: owner, retryOnExpiredToken: true) { source, token in
      try await source.messages(conversationID: conversationID, token: token, owner: owner)
    }
    try validateLockStamp(stamp, account: owner.id)
    cachedMessages[owner.id, default: [:]][conversationID] = loaded
    return loaded
  }

  /// The conversations already known for the account, including one an accepted request
  /// returned, without reading the inbox again.
  public func conversations(owner: AccountRef) throws -> [ChatConversation] {
    try validateOwner(owner)
    return cachedConversations[owner.id] ?? []
  }

  public func messages(conversationID: String, owner: AccountRef) throws -> [ChatMessage] {
    try validateOwner(owner)
    return cachedMessages[owner.id]?[conversationID] ?? []
  }

  public func ingestEvents(_ events: [ChatWireEvent], owner: AccountRef) async throws
    -> ChatIngestReport
  {
    try validateOwner(owner)
    guard let crypto else { throw ChatError.unavailable }
    let stamp = lockStamp(for: owner.id)
    var accepted: [ChatMessage] = []
    var invalidCount = 0
    var unknownCount = 0
    for event in events {
      let verification = try await crypto.verifyAndDecode(event, owner: owner)
      try validateOwner(owner)
      try validateLockStamp(stamp, account: owner.id)
      switch verification {
      case .valid(let message):
        var thread = cachedMessages[owner.id, default: [:]][message.conversationID] ?? []
        if !thread.contains(where: { $0.id == message.id }) {
          thread.append(message)
          cachedMessages[owner.id, default: [:]][message.conversationID] = thread
        }
        accepted.append(message)
      case .invalid:
        invalidCount += 1
      case .unknown:
        unknownCount += 1
      }
    }
    return ChatIngestReport(
      accepted: accepted, rejectedInvalidCount: invalidCount, deferredUnknownCount: unknownCount)
  }

  // MARK: - Persistent Bounded Outbox (CHAT-02)

  public func outboxItems(for owner: AccountRef) async throws -> [ChatOutboxItem] {
    try validateOwner(owner)
    return try await outbox.items(for: owner)
  }

  /// Enqueues an outgoing message with deterministic `dedupKey` coalescing.
  public func enqueueMessage(
    conversationID: String, text: String, dedupKey: String, maxAttempts: Int = 3,
    owner: AccountRef, now: Date = Date()
  ) async throws -> ChatOutboxItem {
    try validateOwner(owner)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !dedupKey.isEmpty else { throw ChatError.emptyMessage }
    let created = ChatOutboxItem(
      dedupKey: dedupKey, conversationID: conversationID, text: trimmed, createdAt: now,
      attempts: 0, maxAttempts: maxAttempts, state: .queued)
    return try await outbox.enqueue(created, for: owner)
  }

  /// Processes queued items that have not reached `maxAttempts`. Persists `.dispatching(attempt:)`
  /// before calling `sendMessage`, never replays a dispatched send on token expiration, and never
  /// auto-retries `.uncertain`, `.dispatching`, or `.exhausted` items.
  @discardableResult
  public func flushOutbox(owner: AccountRef) async throws -> [ChatOutboxItem] {
    try validateOwner(owner)
    guard flushingOutbox[owner] == nil else {
      return try await outbox.items(for: owner)
    }
    let flushToken = UUID()
    flushingOutbox[owner] = flushToken
    defer {
      if flushingOutbox[owner] == flushToken {
        flushingOutbox.removeValue(forKey: owner)
      }
    }
    let stamp = lockStamp(for: owner.id)
    let state = try await keyringState(for: owner)
    if case .recoveryRequired(_, let corrupted) = state {
      throw ChatError.keyringRecoveryRequired(corruptedVersion: corrupted)
    }
    var attempted: Set<String> = []
    while let claim = try await outbox.claimNext(for: owner, excluding: attempted) {
      attempted.insert(claim.dedupKey)
      do {
        let sent = try await withChatToken(owner: owner, retryOnExpiredToken: false) {
          source, token in
          try await source.sendMessage(claim.item, token: token, owner: owner)
        }
        _ = try await outbox.settle(claim, evidence: .confirmed(messageID: sent.id))
        if lockStamp(for: owner.id) == stamp {
          var thread = cachedMessages[owner.id, default: [:]][sent.conversationID] ?? []
          if !thread.contains(where: { $0.id == sent.id }) {
            thread.append(sent)
            cachedMessages[owner.id, default: [:]][sent.conversationID] = thread
          }
        }
      } catch ChatSendFailure.retryable {
        _ = try await outbox.settle(claim, evidence: .definitelyUnsent)
      } catch is OwnershipError {
        _ = try? await outbox.settle(claim, evidence: .uncertain)
        throw OwnershipError.superseded
      } catch {
        _ = try await outbox.settle(claim, evidence: .uncertain)
      }
    }
    return try await outbox.items(for: owner)
  }

  /// Read-only reconciliation of an `.uncertain` outbox item against fresh conversation history.
  public func reconcileOutboxItem(dedupKey: String, owner: AccountRef) async throws
    -> ChatOutboxItem?
  {
    try validateOwner(owner)
    let items = try await outbox.items(for: owner)
    guard let item = items.first(where: { $0.dedupKey == dedupKey }) else { return nil }
    if case .confirmed = item.state { return item }
    let refreshed = try await loadMessages(conversationID: item.conversationID, owner: owner)
    if let matched = refreshed.first(where: { $0.dedupKey == dedupKey }) {
      return try await outbox.confirmFromRead(
        dedupKey: dedupKey, messageID: matched.id, for: owner)
    }
    return try await outbox.items(for: owner).first(where: { $0.dedupKey == dedupKey })
  }

  // MARK: - Private Helpers

  private func withChatToken<Value>(
    owner: AccountRef,
    retryOnExpiredToken: Bool,
    operation: (any ChatServing, CredentialRef) async throws -> Value
  ) async throws -> Value {
    try validateOwner(owner)
    guard let source, let tokens else { throw ChatError.unavailable }
    let initial = try await tokens.currentChatToken(for: owner)
    guard initial.account == owner, initial.audience == .xchat else {
      throw OwnershipError.superseded
    }
    do {
      let value = try await operation(source, initial)
      try validateOwner(owner)
      return value
    } catch ChatError.chatTokenExpired where retryOnExpiredToken {
      // Repair only the `.xchat` credential without touching `.xWeb` or signing out the account.
      let repaired = try await tokens.refreshChatToken(for: owner)
      guard repaired.account == owner, repaired.audience == .xchat else {
        throw OwnershipError.superseded
      }
      let value = try await operation(source, repaired)
      try validateOwner(owner)
      return value
    }
  }

  private func validateOwner(_ owner: AccountRef) throws {
    if let retired = retiredGenerations[owner.id], owner.sessionGeneration <= retired {
      throw OwnershipError.superseded
    }
    if let known = generations[owner.id], owner.sessionGeneration < known {
      throw OwnershipError.superseded
    }
    generations[owner.id] = max(generations[owner.id] ?? 0, owner.sessionGeneration)
    if generations[owner.id] != owner.sessionGeneration {
      throw OwnershipError.superseded
    }
  }

  private func nextOrder() -> UInt64 {
    order &+= 1
    return order
  }

  private func clearAccountMemory(_ account: AccountID) {
    requestMutations.removeValue(forKey: account)
    cachedConversations.removeValue(forKey: account)
    cachedRequests.removeValue(forKey: account)
    cachedMessages.removeValue(forKey: account)
  }
}
