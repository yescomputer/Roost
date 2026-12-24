import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

struct ChatInboxView: View {
  let owner: AccountRef
  let model: ChatModel
  let images: any ImageLoading
  let environment: MediaEnvironment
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
            .emptyStateAction()
            .accessibilityIdentifier("chat-open-on-x")
          }
        }
        .accessibilityIdentifier("chat-unavailable")
      } else {
        inbox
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

  private var inbox: some View {
    ReadingList {
      if let error = model.error {
        Section {
          ChatErrorRow(error: error) { await model.loadInbox() }
        }.accessibilityIdentifier("chat-error")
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
        if !model.requests.isEmpty { requests }
        if !model.conversations.isEmpty {
          Section {
            ForEach(model.conversations) { conversation in
              NavigationLink(value: AppRoute.conversation(conversation.id)) {
                ChatConversationRow(
                  conversation: conversation, owner: owner, images: images,
                  environment: environment)
              }
              .accessibilityIdentifier("chat-conversation-" + conversation.id)
            }
          } header: {
            // Alone on the page, the conversations need no name beyond its title.
            if namesConversations { Text("Conversations") }
          }
        }
      }
    }
    .groupedReadingColumn()
    .overlay {
      // With nothing else to show, the inbox's state is the page; loading fades into empty.
      let shown =
        model.keyringState != .locked && model.conversations.isEmpty && model.requests.isEmpty
        && model.error == nil
      ZStack {
        if shown {
          if model.loadingInbox {
            PageState(loading: Text("Loading messages…"))
          } else {
            PageState(
              empty: Text("No messages yet"), systemImage: "envelope",
              description: Text("Conversations on X appear here.")
            )
            .accessibilityIdentifier("chat-empty")
          }
        }
      }
      .pageStateFade([shown, model.loadingInbox])
    }
    .pageStatusBars(edge: .top) {
      if model.pendingSharedMessageText != nil {
        PageStatusBar(
          systemImage: "square.and.arrow.up",
          Text("Choose a conversation to prefill your shared message.")
        ) {
          PageStatusBarButton("Dismiss", identifier: "chat-shared-prefill-dismiss") {
            model.dismissPendingSharedMessage()
          }
        }
        .accessibilityIdentifier("chat-shared-prefill-notice")
      }
    }
    .refreshable { await model.loadInbox() }
  }

  /// Whether another section stands above the conversations.
  private var namesConversations: Bool {
    if case .recoveryRequired = model.keyringState { return true }
    return !model.requests.isEmpty || model.error != nil
  }

  /// One row opens the requests in place, so they do not push the conversations down the page.
  private var requests: some View {
    Section {
      DisclosureRowHeader(isExpanded: $showsRequests, minHeight: nil) {
        LabeledContent {
          Text(
            verbatim: model.requestsNextCursor == nil
              ? "\(model.requests.count)" : "\(model.requests.count)+"
          )
          .monospacedDigit()
        } label: {
          Text("Message requests")
        }
      }
      .accessibilityIdentifier("chat-requests-toggle")
      if showsRequests {
        ForEach(model.requests) { request in
          VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
            UserRow(
              name: request.sender.name, username: request.sender.username,
              avatar: request.sender.avatarURL, owner: owner, images: images,
              environment: environment
            ) {
              Text(verbatim: request.preview).foregroundStyle(.secondary)
            } trailing: {
              EmptyView()
            }
            // Under the text, as a row's own actions: one prominent call, one capsule family.
            HStack(spacing: ReadingStyle.columnSpacing) {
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
            .controlSize(.regular).buttonBorderShape(.capsule)
            .padding(.leading, ReadingStyle.avatar + ReadingStyle.columnSpacing)
          }
          .accessibilityIdentifier("chat-request-" + request.id)
        }
        if model.requestsNextCursor != nil {
          Button("Load more requests") {
            Task { await model.loadMoreRequests() }
          }
          .readingLinkTint()
          .accessibilityIdentifier("chat-requests-more")
        }
      }
    }
    .accessibilityIdentifier("chat-requests-section")
  }
}

/// A conversation in the inbox: the other person's picture, the title and handle, and the last
/// message ending with its time, as X lists them.
private struct ChatConversationRow: View {
  let conversation: ChatConversation
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    let other =
      conversation.participants.first { $0.id.userID != owner.id.userID }
      ?? conversation.participants.first
    let direct = conversation.participants.count <= 2
    UserRow(
      name: conversation.title, username: direct ? other?.username : nil,
      avatar: other?.avatarURL, owner: owner, images: images, environment: environment
    ) {
      if let preview = conversation.lastMessagePreview {
        DatedText(
          text: AttributedString(preview), date: conversation.updatedAt, font: typography.metadata
        )
        .foregroundStyle(.secondary)
      } else if let updated = conversation.updatedAt {
        ReadingDate(date: updated).foregroundStyle(.secondary)
      }
    } trailing: {
      if conversation.isEncrypted {
        Image(systemName: "lock.fill")
          .font(typography.caption).foregroundStyle(.secondary)
          .accessibilityLabel(Text("Encrypted messages"))
      }
    }
  }
}

/// How a conversation's bubbles are drawn.
private nonisolated enum ChatBubbleMetrics {
  /// A bubble never takes more than this share of the column, so the two sides stay apart.
  static let maximumWidthFraction: CGFloat = 0.75
  static let horizontalPadding: CGFloat = ReadingStyle.cardInset
  static let verticalPadding: CGFloat = ReadingStyle.columnSpacing
  static let cornerRadius: CGFloat = ReadingStyle.floatingRadius
  /// The space above and below each message, so a run of messages reads as one group.
  static let rowSpacing: CGFloat = ReadingStyle.lineGap
}

/// Places its one view at the leading or trailing edge, offering it at most a share of the
/// width, so a bubble wraps at that share and hugs a short message.
private struct ChatBubbleColumn: Layout {
  let trailing: Bool
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let bubble = subviews.first else { return .zero }
    let width = proposal.width ?? .infinity
    let size = bubble.sizeThatFits(offered(width))
    return CGSize(width: proposal.width ?? size.width, height: size.height)
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard let bubble = subviews.first else { return }
    let size = bubble.sizeThatFits(offered(bounds.width))
    bubble.place(
      at: CGPoint(x: trailing ? bounds.maxX - size.width : bounds.minX, y: bounds.minY),
      proposal: ProposedViewSize(size))
  }
  private func offered(_ width: CGFloat) -> ProposedViewSize {
    ProposedViewSize(
      width: width.isFinite ? width * ChatBubbleMetrics.maximumWidthFraction : nil, height: nil)
  }
}

/// One message's bubble. The account's own messages keep the accent tint from the moment they
/// are queued to after X confirms them, so a message never changes colour as it is delivered;
/// what is still on its way says so under the bubble.
private struct ChatBubble: View {
  let text: String
  let mine: Bool
  @Environment(\.readingDisplay.accent) private var accent
  @Environment(\.readingDisplay.typography) private var typography
  var body: some View {
    Text(verbatim: text).font(typography.body)
      .padding(.horizontal, ChatBubbleMetrics.horizontalPadding)
      .padding(.vertical, ChatBubbleMetrics.verticalPadding)
      .background {
        let shape = RoundedRectangle(cornerRadius: ChatBubbleMetrics.cornerRadius)
        if mine {
          shape.fill(accent.opacity(0.18))
        } else {
          shape.fill(.fill.secondary)
        }
      }
      .textSelection(.enabled)
  }
}

struct ChatConversationView: View {
  @Environment(\.openURL) private var openURL
  let conversationID: String
  let owner: AccountRef
  let model: ChatModel
  @State private var draftText = ""
  @State private var pinInput = ""
  @State private var rememberPIN = true
  @State private var sent = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var composing: Bool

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
            .emptyStateAction()
            .accessibilityIdentifier("chat-conversation-open-on-x")
          }
        }
        .accessibilityIdentifier("chat-unavailable")
      } else {
        thread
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

  /// While the key is locked nothing can be read, so the page is the unlock form; otherwise the
  /// messages, as bubbles, start at their newest end with the composer fixed under them.
  @ViewBuilder private var thread: some View {
    if model.keyringState == .locked {
      ReadingForm {
        if let error = model.error {
          Section {
            ChatErrorRow(error: error) { await model.loadConversation(conversationID) }
          }.accessibilityIdentifier("chat-error")
        }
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
      }
    } else {
      messageList
    }
  }

  private var messageList: some View {
    ScrollView {
      LazyVStack(spacing: 0) {
        if let error = model.error {
          ChatErrorRow(error: error) { await model.loadConversation(conversationID) }
            .readingColumn()
            .accessibilityIdentifier("chat-error")
        }
        if case .recoveryRequired(_, let corrupted) = model.keyringState {
          ChatKeyringRecoverySection(
            corruptedVersion: corrupted, pin: $pinInput, busy: model.unlocking, card: true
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
          .padding(.vertical, ReadingStyle.rowTop)
          .readingColumn()
        }
        messages(ChatMessageRuns.timedIDs(messages))
      }
      .padding(.vertical, ReadingStyle.rowTop)
    }
    // Opens at the newest message and stays there as messages arrive or the composer grows.
    .defaultScrollAnchor(.bottom, for: .initialOffset)
    .defaultScrollAnchor(.bottom, for: .sizeChanges)
    .scrollDismissesKeyboard(.interactively)
    .overlay {
      let shown = messages.isEmpty && pendingItems.isEmpty && model.error == nil
      let loading = model.loadingConversationIDs.contains(conversationID)
      ZStack {
        if shown {
          if loading {
            PageState(loading: Text("Loading conversation…"))
          } else {
            PageState(
              empty: Text("No messages in this conversation"),
              systemImage: "bubble.left.and.bubble.right"
            )
            .accessibilityIdentifier("chat-conversation-empty")
          }
        }
      }
      .pageStateFade([shown, loading])
    }
    .refreshable { await model.loadConversation(conversationID) }
    .safeAreaBar(edge: .bottom, spacing: 0) { composer }
  }

  /// A message and the send that becomes it share one identity (its dedup key), so a sent
  /// bubble stays in place when X confirms it and only its "Sending…" line goes.
  private nonisolated enum ThreadRow: Identifiable {
    case message(ChatMessage)
    case pending(ChatOutboxItem)
    var id: String {
      switch self {
      case .message(let message): message.dedupKey.map { "send-" + $0 } ?? message.id
      case .pending(let item): "send-" + item.dedupKey
      }
    }
  }

  private var threadRows: [ThreadRow] {
    let delivered = Set(messages.compactMap(\.dedupKey))
    return messages.map(ThreadRow.message)
      + pendingItems.filter { !delivered.contains($0.dedupKey) }.map(ThreadRow.pending)
  }

  @ViewBuilder private func messages(_ timed: Set<String>) -> some View {
    ForEach(threadRows) { row in
      switch row {
      case .message(let message): messageRow(message, timed: timed)
      case .pending(let item):
        pendingRow(item)
          // A message sent comes up from the field; when X confirms it the bubble turns into
          // its message in place. Messages that arrive are just there.
          // SwiftUI exempts `AnyTransition.opacity` from isolation checking; it is immutable.
          .transition(
            unsafe reduceMotion
              ? .opacity
              : .asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
      }
    }
    // Only the reader's own sends move: a send starting, and a send turning into its message.
    .animation(ReadingStyle.motion(reduced: reduceMotion), value: pendingItems.map(\.dedupKey))
  }

  @ViewBuilder private func messageRow(_ message: ChatMessage, timed: Set<String>) -> some View {
    Group {
      if let systemKind = message.systemKind {
        ChatSystemEventRow(kind: systemKind, date: message.createdAt)
          .chatRow()
          .accessibilityIdentifier("chat-system-message-" + message.id)
      } else {
        let mine = message.sender.userID == owner.id.userID
        ChatBubbleColumn(trailing: mine) {
          VStack(alignment: mine ? .trailing : .leading, spacing: ReadingStyle.lineGap) {
            ChatBubble(text: message.text, mine: mine)
            if timed.contains(message.id) {
              ReadingDate(date: message.createdAt, includesTime: true)
                .font(.caption2).foregroundStyle(.secondary)
            }
          }
        }
        .chatRow()
        .accessibilityIdentifier("chat-message-" + message.id)
      }
    }
  }

  private func pendingRow(_ item: ChatOutboxItem) -> some View {
    // The bubble keeps its width limit; what is still on its way says so under it, across
    // the column, so a longer status does not squeeze into the bubble's share.
    VStack(alignment: .trailing, spacing: ReadingStyle.lineGap) {
      ChatBubbleColumn(trailing: true) { ChatBubble(text: item.text, mine: true) }
      outboxStatus(item)
    }
    .chatRow()
    .accessibilityIdentifier("chat-outbox-" + item.dedupKey)
  }

  @ViewBuilder private func outboxStatus(_ item: ChatOutboxItem) -> some View {
    switch item.state {
    case .queued, .dispatching:
      ChatWorkingStatus(text: Text("Sending…"))
    case .uncertain:
      let checking = model.checkingOutboxKeys.contains(item.dedupKey)
      StatusRow(
        tone: .unknown,
        Text("Delivery could not be confirmed. Check the conversation before sending again."),
        retry: checking
          ? nil
          : RetryAction(title: "Check result", identifier: "chat-check-result") {
            Task { await model.checkOutboxResult(dedupKey: item.dedupKey) }
          })
      if checking {
        ChatWorkingStatus(text: Text("Checking result…"))
          .accessibilityIdentifier("chat-checking-result")
      }
    case .exhausted:
      StatusRow(tone: .failure, Text("Message was not delivered after automatic retries."))
    case .confirmed:
      EmptyView()
    }
  }

  /// A glass field and a round send button over the bottom of the thread, as Messages has them.
  private var composer: some View {
    FloatingGlassGroup(spacing: ReadingStyle.columnSpacing) {
      HStack(alignment: .bottom, spacing: ReadingStyle.columnSpacing) {
        TextField("Message", text: $draftText, axis: .vertical)
          .lineLimit(1...4)
          .focused($composing)
          .padding(.horizontal, ChatBubbleMetrics.horizontalPadding)
          .padding(.vertical, ChatBubbleMetrics.verticalPadding)
          .frame(minHeight: ReadingStyle.minimumTap)
          // Plain glass: an interactive one would flex under a finger selecting text (D25).
          .floatingGlass(in: RoundedRectangle(cornerRadius: ReadingStyle.minimumTap / 2))
          .accessibilityIdentifier("chat-compose-field")
        Button {
          let outgoing = draftText
          draftText = ""
          sent &+= 1
          Task { await model.sendMessage(text: outgoing, in: conversationID) }
        } label: {
          Image(systemName: "arrow.up").font(.body.weight(.semibold))
            .frame(width: ChatComposerMetrics.sendSymbol, height: ChatComposerMetrics.sendSymbol)
        }
        .buttonStyle(.glassProminent).buttonBorderShape(.circle)
        .disabled(!canSend)
        .accessibilityLabel(Text("Send"))
        .accessibilityIdentifier("chat-send")
      }
    }
    .padding(.vertical, ReadingStyle.columnSpacing)
    .readingColumn()
    .readingHaptic(.press, trigger: sent)
  }
}

private nonisolated enum ChatComposerMetrics {
  /// The send symbol's square inside its round glass, so the circle is as tall as the field.
  static let sendSymbol: CGFloat = 30
}

/// Work under way on a message of the account's, under its bubble at the trailing edge: the
/// status row's spinner and footnote, without the row's leading frame.
private struct ChatWorkingStatus: View {
  let text: Text
  var body: some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      ProgressView().controlSize(.small)
      text
    }
    .font(.footnote).foregroundStyle(.secondary)
    .frame(maxWidth: .infinity, alignment: .trailing)
    .accessibilityElement(children: .combine)
  }
}

/// A change to the conversation (encryption, an accepted request), centred between messages.
private struct ChatSystemEventRow: View {
  let kind: ChatSystemEventKind
  let date: Date
  var body: some View {
    VStack(spacing: ReadingStyle.lineGap) {
      Label(ChatSystemEventText.label(kind), systemImage: ChatSystemEventText.symbol(kind))
        .labelStyle(.readingInline)
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, ReadingStyle.cardInset)
        .padding(.vertical, ReadingStyle.componentSpacing)
        .background(.fill.tertiary, in: Capsule())
      ReadingDate(date: date, includesTime: true)
        .font(.caption2).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .center)
  }
}

extension View {
  /// A conversation row: the reading column, and a little space above and below.
  fileprivate func chatRow() -> some View {
    padding(.vertical, ChatBubbleMetrics.rowSpacing).readingColumn()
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
      .font(.footnote).foregroundStyle(.secondary)
      SecureField("Chat PIN", text: $pin)
        .autocorrectionDisabled()
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .accessibilityIdentifier("chat-pin-field")
      Toggle("Remember PIN on this device", isOn: $remember)
        .accessibilityIdentifier("chat-pin-remember")
      Button(recoverMode ? "Recover encryption key" : "Unlock messages", action: submit)
        .primaryConfirmation()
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
  /// Above a conversation's messages, which stay readable, as a card rather than a form section.
  var card = false
  let recover: () -> Void

  var body: some View {
    if card {
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        Text("Key recovery required").font(.headline)
        fields.textFieldStyle(.roundedBorder)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .readingCard()
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("chat-keyring-recovery")
    } else {
      Section {
        fields
      } header: {
        Text("Key recovery required")
      }
      .accessibilityIdentifier("chat-keyring-recovery")
    }
  }

  @ViewBuilder private var fields: some View {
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
      .primaryConfirmation()
      .disabled(busy || pin.trimmingCharacters(in: .whitespacesAndNewlines).count < 4)
      .accessibilityIdentifier("chat-keyring-recover")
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
