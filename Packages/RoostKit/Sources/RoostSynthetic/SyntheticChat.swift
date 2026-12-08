#if DEBUG
  public import Foundation
  public import RoostCredentials
  public import RoostDomain
  public import RoostIdentity

  /// Ephemeral in-memory secret store so synthetic XChat sessions never write to the host Keychain.
  public actor SyntheticChatSecretStore: SecretStore {
    private var entries: [SecretKey: Data] = [:]

    public init() {}

    public func read(_ key: SecretKey) throws -> Data? {
      entries[key]
    }

    public nonisolated var supportsAtomicCommitBarrier: Bool { true }

    public func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
      try replace(key, expected: expected, value: value) { perform in try perform() }
    }

    public func replace(
      _ key: SecretKey, expected: Data?, value: Data?,
      commitBarrier: @Sendable (() throws -> Void) throws -> Void
    ) throws {
      try commitBarrier {
        guard entries[key] == expected else { throw SecretStoreError.changed }
        entries[key] = value
      }
    }
  }

  /// Offline synthetic XChat / DM adapter exercising PIN unlock, message requests, direct
  /// conversations, outbox sends, and account-switch memory teardown without network traffic.
  public actor SyntheticChat: ChatServing, ChatCryptoBridging, ChatTokenProviding {
    public static let defaultPIN = "2468"

    private var unlockedAccounts: Set<AccountID> = []
    private var tokenRevisions: [AccountID: UInt64] = [:]
    private var conversationsByAccount: [AccountID: [ChatConversation]] = [:]
    private var requestsByAccount: [AccountID: [ChatMessageRequest]] = [:]
    private var messagesByAccount: [AccountID: [String: [ChatMessage]]] = [:]
    private var nextMessageSequence: Int = 100

    public init() {}

    public func currentChatToken(for owner: AccountRef) async throws -> CredentialRef {
      let rev = tokenRevisions[owner.id] ?? 1
      tokenRevisions[owner.id] = rev
      return CredentialRef(
        account: owner, audience: .xchat, mode: .bearerToken, revision: rev)
    }

    public func refreshChatToken(for owner: AccountRef) async throws -> CredentialRef {
      let next = (tokenRevisions[owner.id] ?? 1) + 1
      tokenRevisions[owner.id] = next
      return CredentialRef(
        account: owner, audience: .xchat, mode: .bearerToken, revision: next)
    }

    public func keyringVersions(for owner: AccountRef) async throws -> [ChatKeyPairStatus] {
      guard unlockedAccounts.contains(owner.id) else { return [] }
      return [ChatKeyPairStatus(version: 1, isHealthy: true)]
    }

    public func unlock(pin: String, owner: AccountRef) async throws -> [ChatKeyPairStatus] {
      guard pin == Self.defaultPIN else { throw ChatError.invalidPIN }
      unlockedAccounts.insert(owner.id)
      seedIfNeeded(for: owner)
      return [ChatKeyPairStatus(version: 1, isHealthy: true)]
    }

    public func recoverCorruptedLatestKey(
      pin: String, owner: AccountRef
    ) async throws -> [ChatKeyPairStatus] {
      try await unlock(pin: pin, owner: owner)
    }

    public func verifyAndDecode(
      _ event: ChatWireEvent, owner: AccountRef
    ) async throws -> ChatEventVerification {
      if event.payload.hasPrefix("service:"),
        let rawTypeID = Int(event.payload.dropFirst("service:".count)),
        let systemKind = ChatSystemEventKind(serviceContentTypeID: rawTypeID)
      {
        return .valid(
          ChatMessage(
            id: event.eventID,
            conversationID: event.conversationID,
            sender: UserIdentity(userID: "202"),
            text: "",
            createdAt: Date(timeIntervalSince1970: 1_760_000_200),
            verifiedSignature: true,
            systemKind: systemKind,
            isKeyRotation: systemKind == .encryptionKeyChanged
          ))
      }
      guard let sig = event.signature, !sig.isEmpty else { return .unknown }
      guard sig == "valid-sig" else { return .invalid }
      return .valid(
        ChatMessage(
          id: event.eventID,
          conversationID: event.conversationID,
          sender: UserIdentity(userID: "202"),
          text: event.payload,
          createdAt: Date(timeIntervalSince1970: 1_760_000_200),
          verifiedSignature: true
        ))
    }

    public func prepareConversationKeys(
      conversationID: String, participants: [ChatParticipantPublicKey], owner: AccountRef
    ) async throws -> ChatConversationKeyProposal {
      guard unlockedAccounts.contains(owner.id) else { throw ChatError.locked }
      guard !participants.isEmpty else { throw ChatError.recipientHasNoPublicKey }
      for key in participants {
        guard !key.identityPublicKey.isEmpty, !key.signingPublicKey.isEmpty else {
          throw ChatError.recipientHasNoPublicKey
        }
        guard key.identityPublicKeySignature != "invalid-binding" else {
          throw ChatError.keyBindingMismatch
        }
      }
      return ChatConversationKeyProposal(
        conversationID: conversationID,
        conversationKeyVersion: "1",
        participantKeys: participants.map {
          ChatConversationKeyProposal.ParticipantKey(
            userID: $0.userID,
            encryptedConversationKey: "SYNTHETIC-ENC-KEY-\($0.userID)",
            publicKeyVersion: $0.publicKeyVersion)
        },
        actionSignatures: [
          ChatConversationKeyProposal.ActionSignature(
            messageID: "SYNTHETIC-KEY-INIT-\(conversationID)",
            encodedMessageEventDetail: "SYNTHETIC-DETAIL",
            signature: "SYNTHETIC-SIG",
            signatureVersion: "1",
            publicKeyVersion: "1")
        ])
    }

    public func lock(account: AccountID?) async {
      if let account {
        unlockedAccounts.remove(account)
      } else {
        unlockedAccounts.removeAll()
      }
    }

    public func conversations(
      token: CredentialRef, owner: AccountRef
    ) async throws -> [ChatConversation] {
      guard token.audience == .xchat else { throw ChatError.chatTokenExpired }
      seedIfNeeded(for: owner)
      return conversationsByAccount[owner.id] ?? []
    }

    public func requestsPage(
      cursor: String?, token: CredentialRef, owner: AccountRef
    ) async throws -> ChatRequestsPage {
      guard token.audience == .xchat else { throw ChatError.chatTokenExpired }
      seedIfNeeded(for: owner)
      let items = requestsByAccount[owner.id] ?? []
      if cursor == nil {
        return ChatRequestsPage(items: items, nextCursor: nil)
      }
      return ChatRequestsPage(items: [], nextCursor: nil)
    }

    public func mutateRequest(
      _ id: String, decision: ChatRequestDecision, token: CredentialRef, owner: AccountRef
    ) async throws -> ChatConversation? {
      guard token.audience == .xchat else { throw ChatError.chatTokenExpired }
      seedIfNeeded(for: owner)
      var items = requestsByAccount[owner.id] ?? []
      let matched = items.first { $0.id == id }
      items.removeAll { $0.id == id }
      requestsByAccount[owner.id] = items
      guard decision == .accept, let matched else { return nil }
      let promoted = ChatConversation(
        id: matched.id,
        title: matched.sender.name,
        participants: [matched.sender],
        lastMessagePreview: matched.preview,
        updatedAt: matched.createdAt,
        unreadCount: 0,
        isEncrypted: true
      )
      var existing = conversationsByAccount[owner.id] ?? []
      existing.removeAll { $0.id == promoted.id }
      existing.insert(promoted, at: 0)
      conversationsByAccount[owner.id] = existing
      if messagesByAccount[owner.id]?[promoted.id] == nil {
        messagesByAccount[owner.id, default: [:]][promoted.id] = [
          ChatMessage(
            id: "msg-req-\(promoted.id)",
            conversationID: promoted.id,
            sender: matched.sender.id,
            text: matched.preview,
            createdAt: matched.createdAt,
            verifiedSignature: true
          )
        ]
      }
      return promoted
    }

    public func messages(
      conversationID: String, token: CredentialRef, owner: AccountRef
    ) async throws -> [ChatMessage] {
      guard token.audience == .xchat else { throw ChatError.chatTokenExpired }
      seedIfNeeded(for: owner)
      return messagesByAccount[owner.id]?[conversationID] ?? []
    }

    public func openDirectConversation(
      with user: UserIdentity, token: CredentialRef, owner: AccountRef
    ) async throws -> ChatConversation {
      guard token.audience == .xchat else { throw ChatError.chatTokenExpired }
      seedIfNeeded(for: owner)
      let conversationID = "dm-\(owner.id.userID)-\(user.userID)"
      if let existing = conversationsByAccount[owner.id]?.first(where: { $0.id == conversationID })
      {
        return existing
      }
      let participant = ChatParticipant(id: user, name: "Account \(user.userID)")
      let created = ChatConversation(
        id: conversationID,
        title: participant.name,
        participants: [participant],
        lastMessagePreview: nil,
        updatedAt: Date(),
        unreadCount: 0,
        isEncrypted: true
      )
      conversationsByAccount[owner.id, default: []].insert(created, at: 0)
      return created
    }

    public func sendMessage(
      _ item: ChatOutboxItem, token: CredentialRef, owner: AccountRef
    ) async throws -> ChatMessage {
      guard token.audience == .xchat else { throw ChatError.chatTokenExpired }
      seedIfNeeded(for: owner)
      nextMessageSequence += 1
      let sent = ChatMessage(
        id: "msg-synth-\(nextMessageSequence)",
        conversationID: item.conversationID,
        sender: UserIdentity(userID: owner.id.userID),
        text: item.text,
        createdAt: Date(),
        dedupKey: item.dedupKey,
        verifiedSignature: true
      )
      messagesByAccount[owner.id, default: [:]][item.conversationID, default: []].append(sent)
      if var list = conversationsByAccount[owner.id],
        let idx = list.firstIndex(where: { $0.id == item.conversationID })
      {
        let current = list[idx]
        list[idx] = ChatConversation(
          id: current.id, title: current.title, participants: current.participants,
          lastMessagePreview: item.text, updatedAt: sent.createdAt, unreadCount: 0,
          isEncrypted: current.isEncrypted)
        conversationsByAccount[owner.id] = list
      }
      return sent
    }

    private func seedIfNeeded(for owner: AccountRef) {
      guard conversationsByAccount[owner.id] == nil else { return }
      let primaryID = "conv-mina-202"
      let mina = ChatParticipant(
        id: UserIdentity(userID: "202"), name: "Mina Park", username: "minapark")
      conversationsByAccount[owner.id] = [
        ChatConversation(
          id: primaryID,
          title: "Mina Park",
          participants: [mina],
          lastMessagePreview: "Did the offline scroll anchor hold across the refresh?",
          updatedAt: Date(timeIntervalSince1970: 1_760_000_100),
          unreadCount: 1,
          isEncrypted: true
        )
      ]
      requestsByAccount[owner.id] = [
        ChatMessageRequest(
          id: "req-devon-303",
          sender: ChatParticipant(
            id: UserIdentity(userID: "303"), name: "Devon Lin", username: "devonlin"),
          preview: "Sharing notes on the Swift 6 concurrency review.",
          createdAt: Date(timeIntervalSince1970: 1_760_000_050)
        )
      ]
      messagesByAccount[owner.id] = [
        primaryID: [
          ChatMessage(
            id: "msg-seed-1",
            conversationID: primaryID,
            sender: UserIdentity(userID: "202"),
            text: "Did the offline scroll anchor hold across the refresh?",
            createdAt: Date(timeIntervalSince1970: 1_760_000_100),
            verifiedSignature: true
          )
        ]
      ]
    }
  }
#endif
