import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

struct ChatInboxView: View {
  let owner: AccountRef
  let model: ChatModel
  @Environment(\.openURL) private var openURL
  @State private var pinInput = ""
  @State private var rememberPIN = true
  @State private var showsRequests = false

  var body: some View {
    Group {
      if !model.isAvailable {
        ContentUnavailableView {
          Label("Messages unavailable", systemImage: "envelope")
        } description: {
          Text("Direct messages are not supported in this version of Roost yet.")
        } actions: {
          if let url = URL(string: "https://x.com/messages") {
            Button("Open on X") {
              openURL(url)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("chat-open-on-x")
          }
        }
        .accessibilityIdentifier("chat-unavailable")
      } else {
        List {
          if let error = model.error {
            Section {
              ChatErrorRow(error: error) { await model.loadInbox() }
            }.accessibilityIdentifier("chat-error")
          }
          if model.pendingSharedMessageText != nil {
            Section {
              HStack {
                Text("Choose a conversation to prefill your shared message.")
                  .font(.footnote)
                  .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Dismiss") { model.dismissPendingSharedMessage() }
                  .buttonStyle(.bordered)
              }
            }
            .accessibilityIdentifier("chat-shared-prefill-notice")
          }
          if model.keyringState == .locked {
            ChatPINUnlockSection(
              pin: $pinInput, remember: $rememberPIN, busy: model.unlocking,
              recoverMode: false
            ) {
              let submitted = pinInput
              pinInput = ""
              Task { _ = await model.submitPIN(submitted, rememberOnDevice: rememberPIN) }
            }
          } else {
            if case .recoveryRequired(_, let corrupted) = model.keyringState {
              ChatKeyringRecoverySection(
                corruptedVersion: corrupted, pin: $pinInput, busy: model.unlocking
              ) {
                let submitted = pinInput
                pinInput = ""
                Task {
                  _ = await model.submitPIN(
                    submitted, rememberOnDevice: rememberPIN, recoverCorruptedLatest: true)
                }
              }
            }
            if !model.requests.isEmpty {
              // One row opens the requests in place, so they do not push the conversations
              // down the page.
              Section {
                DisclosureGroup(isExpanded: $showsRequests) {
                  ForEach(model.requests) { request in
                    VStack(alignment: .leading, spacing: 6) {
                      HStack(spacing: 6) {
                        Text(verbatim: request.sender.name).font(ReadingStyle.name).lineLimit(1)
                        if let username = request.sender.username {
                          Text(verbatim: "@" + username)
                            .font(ReadingStyle.metadata).foregroundStyle(.secondary).lineLimit(1)
                        }
                      }
                      Text(verbatim: request.preview).font(.subheadline)
                        .foregroundStyle(.secondary).lineLimit(2)
                      HStack(spacing: 12) {
                        Button("Accept") {
                          Task { await model.decideRequest(request.id, decision: .accept) }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("chat-request-accept-" + request.id)
                        Button("Delete", role: .destructive) {
                          Task { await model.decideRequest(request.id, decision: .delete) }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("chat-request-delete-" + request.id)
                      }
                    }
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("chat-request-" + request.id)
                  }
                  if model.requestsNextCursor != nil {
                    Button("Load more requests") {
                      Task { await model.loadMoreRequests() }
                    }
                    .accessibilityIdentifier("chat-requests-more")
                  }
                } label: {
                  LabeledContent {
                    Text(
                      verbatim: model.requestsNextCursor == nil
                        ? "\(model.requests.count)" : "\(model.requests.count)+")
                  } label: {
                    Text("Message requests")
                  }
                }
                .accessibilityIdentifier("chat-requests-toggle")
              }
              .accessibilityIdentifier("chat-requests-section")
            }
            Section("Conversations") {
              if model.loadingInbox && model.conversations.isEmpty {
                InlineState(loading: Text("Loading messages…"))
              } else if model.conversations.isEmpty {
                InlineState(empty: Text("No messages yet")).accessibilityIdentifier("chat-empty")
              } else {
                ForEach(model.conversations) { conversation in
                  NavigationLink(value: AppRoute.conversation(conversation.id)) {
                    VStack(alignment: .leading, spacing: 4) {
                      HStack {
                        Text(verbatim: conversation.title).font(ReadingStyle.name).lineLimit(1)
                        Spacer()
                        if conversation.isEncrypted {
                          Image(systemName: "lock.fill")
                            .font(.caption2).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        }
                        if let updated = conversation.updatedAt {
                          ReadingDate(date: updated)
                            .font(ReadingStyle.metadata).foregroundStyle(.secondary)
                        }
                      }
                      if let preview = conversation.lastMessagePreview {
                        Text(verbatim: preview)
                          .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                      }
                    }
                    .padding(.vertical, 2)
                  }
                  .accessibilityIdentifier("chat-conversation-" + conversation.id)
                }
              }
            }
          }
        }
        .refreshable { await model.loadInbox() }
      }
    }
    .navigationTitle("Messages")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("chat-inbox-page")
    .task(id: owner) {
      await model.loadInbox()
    }
    .onDisappear { pinInput = "" }
  }
}

struct ChatConversationView: View {
  @Environment(\.readingDisplay.accent) private var readingAccent
  @Environment(\.openURL) private var openURL
  let conversationID: String
  let owner: AccountRef
  let model: ChatModel
  @State private var draftText = ""
  @State private var pinInput = ""
  @State private var rememberPIN = true

  private var conversation: ChatConversation? {
    model.conversations.first { $0.id == conversationID }
  }

  private var messages: [ChatMessage] {
    model.messagesByConversation[conversationID] ?? []
  }

  private var pendingItems: [ChatOutboxItem] {
    model.outbox(for: conversationID)
  }

  private var canSend: Bool {
    guard model.isAvailable else { return false }
    if case .healthy = model.keyringState {
      // A message already on its way does not hold back the next one.
      return !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    return false
  }

  private var webConversationURL: URL? {
    var components = URLComponents()
    components.scheme = "https"
    components.host = "x.com"
    if !conversationID.isEmpty, !conversationID.contains("/"), !conversationID.contains("\\"),
      conversationID != ".", conversationID != ".."
    {
      components.path = "/messages/\(conversationID)"
    } else {
      components.path = "/messages"
    }
    return components.url ?? URL(string: "https://x.com/messages")
  }

  var body: some View {
    Group {
      if !model.isAvailable {
        ContentUnavailableView {
          Label("Conversation unavailable", systemImage: "envelope")
        } description: {
          Text("Direct messages are not supported in this version of Roost yet.")
        } actions: {
          if let url = webConversationURL {
            Button("Open on X") {
              openURL(url)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("chat-conversation-open-on-x")
          }
        }
        .accessibilityIdentifier("chat-unavailable")
      } else {
        List {
          if let error = model.error {
            Section {
              ChatErrorRow(error: error) { await model.loadConversation(conversationID) }
            }.accessibilityIdentifier("chat-error")
          }
          if model.keyringState == .locked {
            ChatPINUnlockSection(
              pin: $pinInput, remember: $rememberPIN, busy: model.unlocking,
              recoverMode: false
            ) {
              let submitted = pinInput
              pinInput = ""
              Task {
                if await model.submitPIN(
                  submitted, rememberOnDevice: rememberPIN, inConversation: true)
                {
                  await model.loadConversation(conversationID)
                }
              }
            }
          } else {
            if case .recoveryRequired(_, let corrupted) = model.keyringState {
              ChatKeyringRecoverySection(
                corruptedVersion: corrupted, pin: $pinInput, busy: model.unlocking
              ) {
                let submitted = pinInput
                pinInput = ""
                Task {
                  if await model.submitPIN(
                    submitted, rememberOnDevice: rememberPIN, recoverCorruptedLatest: true,
                    inConversation: true)
                  {
                    await model.loadConversation(conversationID)
                  }
                }
              }
            }
            Section {
              if model.loadingConversationIDs.contains(conversationID) && messages.isEmpty {
                InlineState(loading: Text("Loading conversation…"))
              } else if messages.isEmpty && pendingItems.isEmpty {
                InlineState(empty: Text("No messages in this conversation"))
                  .accessibilityIdentifier("chat-conversation-empty")
              } else {
                let timed = ChatMessageRuns.timedIDs(messages)
                ForEach(messages) { message in
                  if let systemKind = message.systemKind {
                    VStack(spacing: 4) {
                      Label(
                        ChatSystemEventText.label(systemKind),
                        systemImage: ChatSystemEventText.symbol(systemKind)
                      )
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .padding(.horizontal, 12)
                      .padding(.vertical, 6)
                      .background(.quaternary, in: Capsule())
                      ReadingDate(date: message.createdAt, includesTime: true)
                        .font(.caption2).foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("chat-system-message-" + message.id)
                  } else {
                    VStack(
                      alignment: message.sender.userID == owner.id.userID ? .trailing : .leading,
                      spacing: 4
                    ) {
                      Text(verbatim: message.text)
                        .padding(10)
                        .background(
                          message.sender.userID == owner.id.userID
                            ? readingAccent.opacity(0.18) : Color.secondary.opacity(0.14),
                          in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius)
                        )
                      if timed.contains(message.id) {
                        ReadingDate(date: message.createdAt, includesTime: true)
                          .font(.caption2).foregroundStyle(.secondary)
                      }
                    }
                    .frame(
                      maxWidth: .infinity,
                      alignment: message.sender.userID == owner.id.userID ? .trailing : .leading
                    )
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("chat-message-" + message.id)
                  }
                }
              }
              ForEach(pendingItems) { item in
                VStack(alignment: .trailing, spacing: 6) {
                  Text(verbatim: item.text)
                    .padding(10)
                    .background(
                      .quaternary, in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
                  switch item.state {
                  case .queued, .dispatching:
                    StatusRow(working: Text("Sending…")).fixedSize()
                  case .uncertain:
                    let checking = model.checkingOutboxKeys.contains(item.dedupKey)
                    StatusRow(
                      tone: .unknown,
                      Text(
                        "Delivery could not be confirmed. Check the conversation before sending again."
                      ),
                      retry: checking
                        ? nil
                        : RetryAction(title: "Check result", identifier: "chat-check-result") {
                          Task { await model.checkOutboxResult(dedupKey: item.dedupKey) }
                        })
                    if checking {
                      StatusRow(working: Text("Checking result…")).fixedSize()
                        .accessibilityIdentifier("chat-checking-result")
                    }
                  case .exhausted:
                    StatusRow(
                      tone: .failure, Text("Message was not delivered after automatic retries."))
                  case .confirmed:
                    EmptyView()
                  }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("chat-outbox-" + item.dedupKey)
              }
            }
          }
        }
        .refreshable { await model.loadConversation(conversationID) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if model.keyringState != .locked {
            HStack(spacing: 8) {
              TextField("Message", text: $draftText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("chat-compose-field")
              Button("Send") {
                let outgoing = draftText
                draftText = ""
                Task { await model.sendMessage(text: outgoing, in: conversationID) }
              }
              .buttonStyle(.borderedProminent)
              .disabled(!canSend)
              .accessibilityIdentifier("chat-send")
            }
            .padding(.horizontal, ReadingStyle.pageInset)
            .padding(.vertical, 10)
            .background(.bar)
          }
        }
      }
    }
    .navigationTitle(conversation?.title ?? String(localized: "Conversation"))
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("chat-conversation-page")
    .task(id: owner) {
      if draftText.isEmpty, let shared = model.consumePendingSharedText(for: conversationID) {
        draftText = shared
      }
      await model.loadConversation(conversationID)
    }
    .onChange(of: model.pendingSharedTextByConversation[conversationID]) {
      if draftText.isEmpty, let shared = model.consumePendingSharedText(for: conversationID) {
        draftText = shared
      }
    }
    .onChange(of: model.pendingSharedMessageText) {
      if draftText.isEmpty, let shared = model.consumePendingSharedText(for: conversationID) {
        draftText = shared
      }
    }
    .onDisappear { pinInput = "" }
  }
}

private struct ChatPINUnlockSection: View {
  @Binding var pin: String
  @Binding var remember: Bool
  let busy: Bool
  let recoverMode: Bool
  let submit: () -> Void

  var body: some View {
    Section {
      Text(
        "Enter your X Chat PIN to unlock encrypted messages on this device. Your PIN stays in the device-only Keychain and never syncs."
      )
      .font(.subheadline).foregroundStyle(.secondary)
      SecureField("Chat PIN", text: $pin)
        .autocorrectionDisabled()
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .accessibilityIdentifier("chat-pin-field")
      Toggle("Remember PIN on this device", isOn: $remember)
        .accessibilityIdentifier("chat-pin-remember")
      Button(recoverMode ? "Recover encryption key" : "Unlock messages", action: submit)
        .buttonStyle(.borderedProminent)
        .disabled(busy || pin.trimmingCharacters(in: .whitespacesAndNewlines).count < 4)
        .accessibilityIdentifier("chat-pin-unlock")
    } header: {
      Text("Encrypted messages")
    }
  }
}

private struct ChatKeyringRecoverySection: View {
  let corruptedVersion: Int
  @Binding var pin: String
  let busy: Bool
  let recover: () -> Void

  var body: some View {
    Section {
      Text(
        "Your latest encryption key (v\(corruptedVersion)) needs recovery before sending new messages. Earlier encrypted messages remain readable."
      )
      .font(.footnote).foregroundStyle(.secondary)
      SecureField("Chat PIN", text: $pin)
        .autocorrectionDisabled()
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .accessibilityIdentifier("chat-recovery-pin-field")
      Button("Recover encryption key", action: recover)
        .buttonStyle(.borderedProminent)
        .disabled(busy || pin.trimmingCharacters(in: .whitespacesAndNewlines).count < 4)
        .accessibilityIdentifier("chat-keyring-recover")
    } header: {
      Text("Key recovery required")
    }
    .accessibilityIdentifier("chat-keyring-recovery")
  }
}

private enum ChatSystemEventText {
  static func label(_ kind: ChatSystemEventKind) -> LocalizedStringKey {
    switch kind {
    case .encryptionEnabled:
      "This conversation is now end-to-end encrypted"
    case .encryptionKeyChanged:
      "Conversation encryption keys updated"
    case .messageRequestAccepted:
      "Message request accepted"
    case .unsupported:
      "Unsupported conversation update"
    }
  }

  static func symbol(_ kind: ChatSystemEventKind) -> String {
    switch kind {
    case .encryptionEnabled: "lock.fill"
    case .encryptionKeyChanged: "key.fill"
    case .messageRequestAccepted: "checkmark.circle"
    case .unsupported: "info.circle"
    }
  }
}

/// A chat failure with its symbol; one that a fresh read can clear offers to read again.
private struct ChatErrorRow: View {
  let error: ChatError
  let reload: () async -> Void
  var body: some View {
    StatusRow(
      tone: error == .uncertainDelivery ? .unknown : .failure, Text(ChatErrorMessage.text(error)),
      retry: error == .unavailable ? RetryAction { Task { await reload() } } : nil)
  }
}

private enum ChatErrorMessage {
  static func text(_ error: ChatError) -> LocalizedStringKey {
    switch error {
    case .invalidPIN:
      "That PIN did not unlock your encrypted messages."
    case .keyringRecoveryRequired:
      "Your latest encryption key needs recovery before sending new messages."
    case .chatTokenExpired:
      "Your chat session expired and could not be refreshed."
    case .recipientHasNoPublicKey:
      "This person hasn't set up encrypted chat yet."
    case .keyBindingMismatch:
      "Encryption key verification failed."
    case .uncertainDelivery:
      "Delivery could not be confirmed. Check the conversation before sending again."
    case .retryExhausted:
      "Message was not delivered after automatic retries."
    case .corruptJournal:
      "Saved outbox data could not be read."
    case .outboxFull:
      "Too many pending messages are waiting in the outbox."
    case .messageTooLarge:
      "This message is too large to save in the outbox."
    case .unavailable, .locked, .emptyMessage, .duplicateInFlight:
      "Messages could not be loaded right now."
    }
  }
}

/// A run is one person's messages sent within a few minutes of each other; only its last
/// message shows the time, as on X.
nonisolated enum ChatMessageRuns {
  static let gap: TimeInterval = 5 * 60

  /// The messages that end a run and so show their time, in whatever order they are listed.
  static func timedIDs(_ messages: [ChatMessage]) -> Set<String> {
    let ordered = messages.enumerated().sorted {
      ($0.element.createdAt, $0.offset) < ($1.element.createdAt, $1.offset)
    }.map(\.element)
    var timed = Set<String>()
    for (index, message) in ordered.enumerated() where message.systemKind == nil {
      let next = ordered.indices.contains(index + 1) ? ordered[index + 1] : nil
      let continues =
        next.map {
          $0.systemKind == nil && $0.sender == message.sender
            && $0.createdAt.timeIntervalSince(message.createdAt) < gap
        } ?? false
      if !continues { timed.insert(message.id) }
    }
    return timed
  }
}
