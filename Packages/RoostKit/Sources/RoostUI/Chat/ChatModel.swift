public import Foundation
public import Observation
public import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
import SwiftUI

/// Account-scoped presentation model for XChat / Direct Messages.
/// Tears down decrypted messages and keyring unlock state on account switch or removal,
/// and keeps recovery PINs exclusively in device-only Keychain (`ChatPINStore`).
@MainActor @Observable
public final class ChatModel {
  private let coordinator: ChatCoordinator
  private let pinStore: any ChatPINStoring
  private let diagnostics: Diagnostics
  @ObservationIgnored private let acknowledgeSharedMessage: (@MainActor (UUID) -> Void)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var activeTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var pendingGeneralQueue: [PendingSharedMessage] = []
  @ObservationIgnored private var pendingTargetedQueues: [String: [PendingSharedMessage]] = [:]

  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var isAvailable = false
  public private(set) var keyringState: ChatKeyringState = .locked
  public private(set) var conversations: [ChatConversation] = []
  public private(set) var requests: [ChatMessageRequest] = []
  public private(set) var requestsNextCursor: String?
  public private(set) var messagesByConversation: [String: [ChatMessage]] = [:]
  public private(set) var outboxItems: [ChatOutboxItem] = []
  public private(set) var checkingOutboxKeys: Set<String> = []
  public private(set) var loadingInbox = false
  public private(set) var loadingConversationIDs: Set<String> = []
  /// Conversations with a send under way; a further message can still be queued meanwhile.
  public private(set) var sendingConversationIDs: Set<String> = []
  @ObservationIgnored private var sendsInFlight: [String: Int] = [:]
  public private(set) var unlocking = false
  public private(set) var error: ChatError?
  /// Shared text waiting to prefill a conversation input; cleared from memory on account switch
  /// while durable items remain in `ShareInbox` until consumed or dismissed.
  public private(set) var pendingSharedMessageText: String?
  public private(set) var pendingSharedTextByConversation: [String: String] = [:]

  @discardableResult
  public func stageSharedMessage(_ message: PendingSharedMessage, owner: AccountRef) -> Bool {
    guard !isInvalidated, self.owner == owner else { return false }
    let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    if let conversationID = message.conversationID, !conversationID.isEmpty {
      var queue = pendingTargetedQueues[conversationID] ?? []
      guard !queue.contains(where: { $0.id == message.id }) else { return false }
      queue.append(message)
      pendingTargetedQueues[conversationID] = queue
    } else {
      guard !pendingGeneralQueue.contains(where: { $0.id == message.id }) else { return false }
      pendingGeneralQueue.append(message)
    }
    syncPendingSharedSummary()
    return true
  }

  public func stageSharedMessage(_ text: String, conversationID: String?, owner: AccountRef) {
    stageSharedMessage(
      PendingSharedMessage(id: UUID(), conversationID: conversationID, text: text), owner: owner)
  }

  public func consumePendingSharedText(for conversationID: String) -> String? {
    if var queue = pendingTargetedQueues[conversationID], !queue.isEmpty {
      let item = queue.removeFirst()
      if queue.isEmpty {
        pendingTargetedQueues.removeValue(forKey: conversationID)
      } else {
        pendingTargetedQueues[conversationID] = queue
      }
      syncPendingSharedSummary()
      acknowledgeSharedMessage?(item.id)
      return item.text
    }
    guard !pendingGeneralQueue.isEmpty else { return nil }
    let item = pendingGeneralQueue.removeFirst()
    syncPendingSharedSummary()
    acknowledgeSharedMessage?(item.id)
    return item.text
  }

  public func dismissPendingSharedMessage() {
    guard !pendingGeneralQueue.isEmpty else { return }
    let item = pendingGeneralQueue.removeFirst()
    syncPendingSharedSummary()
    acknowledgeSharedMessage?(item.id)
  }

  public func refreshAvailability() async -> Bool {
    let available = await coordinator.isAvailable
    isAvailable = available
    return available
  }

  private func syncPendingSharedSummary() {
    pendingSharedMessageText = pendingGeneralQueue.first?.text
    pendingSharedTextByConversation = pendingTargetedQueues.compactMapValues { $0.first?.text }
  }

  public init(
    coordinator: ChatCoordinator,
    pinStore: any ChatPINStoring,
    diagnostics: Diagnostics = Diagnostics(category: .ui),
    acknowledgeSharedMessage: (@MainActor (UUID) -> Void)? = nil,
    owner: AccountRef? = nil
  ) {
    self.coordinator = coordinator
    self.pinStore = pinStore
    self.diagnostics = diagnostics
    self.acknowledgeSharedMessage = acknowledgeSharedMessage
    self.owner = owner
    Task { @MainActor [weak self] in
      let available = await coordinator.isAvailable
      if let self, !self.isInvalidated {
        self.isAvailable = available
      }
    }
  }

  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    cancelActiveTasks()
    generation = UUID()
    resetDecryptedPresentation()
    if let owner {
      let coordinator = self.coordinator
      Task {
        await coordinator.lockMemory(account: owner.id)
      }
    }
  }

  /// Clears decrypted UI state and locks this scope's account memory in `ChatCoordinator` when
  /// the main window switches away while a secondary post window keeps the scope alive.
  public func lockAccountMemory() {
    let target = owner?.id
    cancelActiveTasks()
    generation = UUID()
    resetDecryptedPresentation()
    guard let target else { return }
    let coordinator = self.coordinator
    Task {
      await coordinator.lockMemory(account: target)
    }
  }

  /// Unlocks with a saved PIN when one exists and returns the keyring state it settled on, so
  /// callers need not ask the coordinator again; nil when the account changed meanwhile.
  @discardableResult
  public func prepareUnlockIfSaved() async -> ChatKeyringState? {
    guard !isInvalidated, let owner else { return nil }
    let token = generation
    isAvailable = await coordinator.isAvailable
    guard isCurrent(owner, token), isAvailable else { return nil }
    if let current = try? await coordinator.keyringState(for: owner), current != .locked {
      guard isCurrent(owner, token) else { return nil }
      keyringState = current
      return current
    }
    var attemptedPIN: String?
    do {
      guard let savedPIN = try await pinStore.read(owner.id) else { return keyringState }
      guard isCurrent(owner, token) else { return nil }
      attemptedPIN = savedPIN
      let state = try await coordinator.unlock(pin: savedPIN, owner: owner)
      guard isCurrent(owner, token) else { return nil }
      keyringState = state
      if case .recoveryRequired = state {
        diagnostics.record(.chatKeyringFailed, cause: .invalidState)
      }
      return state
    } catch ChatError.invalidPIN {
      guard isCurrent(owner, token) else { return nil }
      if let attemptedPIN {
        do {
          try await pinStore.clear(for: owner, ifMatching: attemptedPIN)
        } catch {
          diagnostics.record(.chatPINClearFailed, cause: .storage)
        }
      }
      guard isCurrent(owner, token) else { return nil }
      keyringState = .locked
      return .locked
    } catch is ChatPINError {
      guard isCurrent(owner, token) else { return nil }
      do {
        try await pinStore.clearIfCorrupt(for: owner)
      } catch {
        diagnostics.record(.chatPINClearFailed, cause: .storage)
      }
      guard isCurrent(owner, token) else { return nil }
      keyringState = .locked
      return .locked
    } catch {
      diagnostics.record(.chatKeyringFailed, cause: FailureCategory.classify(error))
      return isCurrent(owner, token) ? keyringState : nil
    }
  }

  /// `inConversation` unlocks for one open conversation, which loads only its own messages
  /// afterwards; the inbox lists are not read again.
  @discardableResult
  public func submitPIN(
    _ rawPIN: String, rememberOnDevice: Bool = true, recoverCorruptedLatest: Bool = false,
    inConversation: Bool = false
  ) async -> Bool {
    guard !isInvalidated, let owner, !unlocking else { return false }
    let validated: String
    do {
      validated = try ChatPINValidation.validate(rawPIN)
    } catch {
      self.error = .invalidPIN
      return false
    }
    let token = generation
    unlocking = true
    error = nil
    defer { if isCurrent(owner, token) { unlocking = false } }
    do {
      let state =
        if recoverCorruptedLatest {
          try await coordinator.recoverKeyring(pin: validated, owner: owner)
        } else {
          try await coordinator.unlock(pin: validated, owner: owner)
        }
      guard isCurrent(owner, token) else { return false }
      keyringState = state
      if rememberOnDevice {
        try? await pinStore.save(validated, for: owner)
      }
      if !inConversation { await refreshUnlockedState(owner: owner, token: token) }
      return true
    } catch let chatError as ChatError {
      guard isCurrent(owner, token) else { return false }
      if chatError == .invalidPIN {
        do {
          try await pinStore.clear(for: owner, ifMatching: validated)
        } catch {
          diagnostics.record(.chatPINClearFailed, cause: .storage)
        }
      }
      guard isCurrent(owner, token) else { return false }
      self.error = chatError
      diagnostics.record(.chatKeyringFailed, cause: .authentication)
      return false
    } catch {
      guard isCurrent(owner, token) else { return false }
      self.error = .unavailable
      diagnostics.record(.chatKeyringFailed, cause: FailureCategory.classify(error))
      return false
    }
  }

  public func loadInbox() async {
    guard !isInvalidated, let owner else { return }
    let token = generation
    isAvailable = await coordinator.isAvailable
    guard isCurrent(owner, token), isAvailable else { return }
    loadingInbox = true
    error = nil
    defer { if isCurrent(owner, token) { loadingInbox = false } }
    guard let state = await prepareUnlockIfSaved(), isCurrent(owner, token), state != .locked
    else { return }
    await refreshUnlockedState(owner: owner, token: token)
  }

  public func loadMoreRequests() async {
    guard !isInvalidated, let owner, let cursor = requestsNextCursor else { return }
    let token = generation
    do {
      let (merged, nextCursor) = try await coordinator.loadRequestsPage(
        cursor: cursor, owner: owner)
      guard isCurrent(owner, token) else { return }
      requests = merged
      requestsNextCursor = nextCursor
    } catch let chatError as ChatError {
      if isCurrent(owner, token) { error = chatError }
    } catch {
      if isCurrent(owner, token) { self.error = .unavailable }
    }
  }

  public func decideRequest(_ id: String, decision: ChatRequestDecision) async {
    guard !isInvalidated, let owner else { return }
    let token = generation
    error = nil
    do {
      let remaining = try await coordinator.mutateRequest(id, decision: decision, owner: owner)
      guard isCurrent(owner, token) else { return }
      requests = remaining
      // The accepted conversation came back with the acceptance; the inbox is not read again.
      if decision == .accept {
        let updated = try await coordinator.conversations(owner: owner)
        if isCurrent(owner, token) { conversations = updated }
      }
    } catch let chatError as ChatError {
      if isCurrent(owner, token) { error = chatError }
    } catch {
      if isCurrent(owner, token) { self.error = .unavailable }
    }
  }

  public func loadConversation(_ conversationID: String) async {
    guard !isInvalidated, let owner, !conversationID.isEmpty else { return }
    let token = generation
    isAvailable = await coordinator.isAvailable
    guard isCurrent(owner, token), isAvailable else { return }
    loadingConversationIDs.insert(conversationID)
    error = nil
    defer {
      if isCurrent(owner, token) { loadingConversationIDs.remove(conversationID) }
    }
    guard let state = await prepareUnlockIfSaved(), isCurrent(owner, token), state != .locked
    else { return }
    do {
      let loaded = try await coordinator.loadMessages(conversationID: conversationID, owner: owner)
      let outbox = try await coordinator.outboxItems(for: owner)
      guard isCurrent(owner, token) else { return }
      messagesByConversation[conversationID] = loaded
      outboxItems = outbox
    } catch let chatError as ChatError {
      if isCurrent(owner, token) { error = chatError }
    } catch {
      if isCurrent(owner, token) { self.error = .unavailable }
    }
  }

  public func openDirectConversation(with user: UserIdentity) async -> ChatConversation? {
    guard !isInvalidated, let owner, user.userID != owner.id.userID else { return nil }
    let token = generation
    await prepareUnlockIfSaved()
    guard isCurrent(owner, token) else { return nil }
    do {
      let conversation = try await coordinator.openDirectConversation(with: user, owner: owner)
      guard isCurrent(owner, token) else { return nil }
      if !conversations.contains(where: { $0.id == conversation.id }) {
        conversations.insert(conversation, at: 0)
      }
      return conversation
    } catch let chatError as ChatError {
      if isCurrent(owner, token) { error = chatError }
      return nil
    } catch {
      if isCurrent(owner, token) { self.error = .unavailable }
      return nil
    }
  }

  /// Queues the message and shows it at once in the conversation's outbox, so it never vanishes
  /// while it travels; further messages can be queued before it is answered.
  public func sendMessage(text: String, in conversationID: String, dedupKey: String? = nil) async {
    guard !isInvalidated, let owner else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let token = generation
    guard isCurrent(owner, token) else { return }
    sendsInFlight[conversationID, default: 0] += 1
    sendingConversationIDs.insert(conversationID)
    error = nil
    defer {
      if isCurrent(owner, token) {
        let remaining = (sendsInFlight[conversationID] ?? 1) - 1
        sendsInFlight[conversationID] = remaining > 0 ? remaining : nil
        if remaining <= 0 { sendingConversationIDs.remove(conversationID) }
      }
    }
    let key = dedupKey ?? UUID().uuidString.lowercased()
    do {
      guard isCurrent(owner, token) else { return }
      let queued = try await coordinator.enqueueMessage(
        conversationID: conversationID, text: trimmed, dedupKey: key, owner: owner)
      guard isCurrent(owner, token) else { return }
      if let index = outboxItems.firstIndex(where: { $0.dedupKey == queued.dedupKey }) {
        outboxItems[index] = queued
      } else {
        outboxItems.append(queued)
      }
      let flushed = try await coordinator.flushOutbox(owner: owner)
      let thread = try await coordinator.messages(conversationID: conversationID, owner: owner)
      guard isCurrent(owner, token) else { return }
      outboxItems = flushed
      messagesByConversation[conversationID] = thread
    } catch let chatError as ChatError {
      guard isCurrent(owner, token) else { return }
      error = chatError
      await refreshOutbox(owner: owner, token: token)
    } catch {
      guard isCurrent(owner, token) else { return }
      self.error = .unavailable
      await refreshOutbox(owner: owner, token: token)
    }
  }

  /// The outbox as saved, after a send that failed part-way, so its row shows where it stopped.
  private func refreshOutbox(owner: AccountRef, token: UUID) async {
    guard let outbox = try? await coordinator.outboxItems(for: owner), isCurrent(owner, token)
    else { return }
    outboxItems = outbox
  }

  /// Read-only reconciliation of an `.uncertain` outbox message without replaying the send.
  public func checkOutboxResult(dedupKey: String) async {
    guard !isInvalidated, let owner, !checkingOutboxKeys.contains(dedupKey) else { return }
    let token = generation
    checkingOutboxKeys.insert(dedupKey)
    defer {
      if isCurrent(owner, token) { checkingOutboxKeys.remove(dedupKey) }
    }
    do {
      if let item = try await coordinator.reconcileOutboxItem(dedupKey: dedupKey, owner: owner) {
        let outbox = try await coordinator.outboxItems(for: owner)
        let thread = try await coordinator.messages(
          conversationID: item.conversationID, owner: owner)
        guard isCurrent(owner, token) else { return }
        outboxItems = outbox
        messagesByConversation[item.conversationID] = thread
      }
    } catch let chatError as ChatError {
      if isCurrent(owner, token) { error = chatError }
    } catch {
      if isCurrent(owner, token) { self.error = .unavailable }
    }
  }

  public func outbox(for conversationID: String) -> [ChatOutboxItem] {
    outboxItems.filter { item in
      guard item.conversationID == conversationID else { return false }
      if case .confirmed = item.state { return false }
      return true
    }
  }

  private func refreshUnlockedState(owner: AccountRef, token: UUID) async {
    do {
      let loadedConversations = try await coordinator.loadConversations(owner: owner)
      let (loadedRequests, nextCursor) = try await coordinator.loadRequestsPage(
        cursor: nil, owner: owner)
      let outbox = try await coordinator.outboxItems(for: owner)
      guard isCurrent(owner, token) else { return }
      conversations = loadedConversations
      requests = loadedRequests
      requestsNextCursor = nextCursor
      outboxItems = outbox
    } catch let chatError as ChatError {
      if isCurrent(owner, token) { error = chatError }
    } catch {
      if isCurrent(owner, token) { self.error = .unavailable }
    }
  }

  private func resetDecryptedPresentation() {
    keyringState = .locked
    conversations = []
    requests = []
    requestsNextCursor = nil
    messagesByConversation = [:]
    outboxItems = []
    checkingOutboxKeys = []
    loadingInbox = false
    loadingConversationIDs = []
    sendingConversationIDs = []
    sendsInFlight = [:]
    unlocking = false
    error = nil
    pendingGeneralQueue = []
    pendingTargetedQueues = [:]
    pendingSharedMessageText = nil
    pendingSharedTextByConversation = [:]
  }

  private func cancelActiveTasks() {
    for task in activeTasks.values { task.cancel() }
    activeTasks.removeAll()
  }

  private func isCurrent(_ expected: AccountRef, _ token: UUID) -> Bool {
    !isInvalidated && owner == expected && generation == token
  }
}
