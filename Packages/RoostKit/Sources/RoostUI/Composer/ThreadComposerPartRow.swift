#if canImport(UIKit)
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostText
  import SwiftUI
  import UIKit

  /// One part of a thread as a post of a conversation: the account's avatar, with the
  /// timeline's line down to the next part, beside the name, the text in the post editor's own
  /// editor and the part's attachments. Its "More" menu moves or removes it. It observes only its
  /// own keyed text, so typing in one part does not redraw the others.
  struct ThreadComposerPartRow<RecoveryStatus: View>: View {
    let model: ThreadComposerModel
    let item: Draft
    let index: Int
    let confirmed: ThreadPostConfirmation?
    let partStatus: LocalizedStringKey?
    let canEdit: Bool
    let keepFieldEnabled: Bool
    let closeDisabled: Bool
    let showsRecoveryStatus: Bool
    let focusRequest: UInt64
    let canMoveUp: Bool
    let canMoveDown: Bool
    let listSpace: Namespace.ID
    let geometryStore: ThreadComposerGeometryStore
    let focusChanged: (Bool) -> Void
    let onFocusedEditorHeightChanged: (UUID) -> Void
    let onOpenPostedPart: (URL) -> Void
    let onEditDetails: () -> Void
    let onMove: (_ up: Bool) -> Void
    let onRemove: () -> Void
    @ViewBuilder let recoveryStatus: () -> RecoveryStatus
    @Environment(\.readingDisplay) private var display
    @State private var focused = false

    var body: some View {
      let layout = ReadingLayout(display.density)
      ComposerThreadColumn(owner: model.owner) {
        title
      } content: {
        VStack(alignment: .leading, spacing: layout.componentSpacing) {
          if confirmed != nil {
            Text(item.text).font(display.typography.body)
              .readingLineSpacing(item.text).textSelection(.enabled)
          } else {
            ThreadPartEditor(
              model: model, itemID: item.id,
              enabled: canEdit || keepFieldEnabled, focusRequest: focusRequest,
              focusChanged: { value in
                focused = value
                focusChanged(value)
              })
          }
        }
        .onGeometryChange(for: ThreadComposerVerticalSpan.self) { [listSpace] proxy in
          let frame = proxy.frame(in: .named(listSpace))
          return ThreadComposerVerticalSpan(minY: frame.minY, maxY: frame.maxY)
        } action: { previous, current in
          geometryStore.editorSpans[item.id] = current
          if focused, abs(current.height - previous.height) > 0.5 {
            onFocusedEditorHeightChanged(item.id)
          }
        }
        if showsRecoveryStatus { recoveryStatus() }
        if !item.attachments.isEmpty { attachments }
        if let confirmation = confirmed,
          let url = CanonicalLink.post(confirmation.post, username: nil)
        {
          Button {
            onOpenPostedPart(url)
          } label: {
            Text("Open posted part").font(.footnote).overhangingTarget()
          }
          .disabled(closeDisabled).buttonStyle(.borderless)
          .accessibilityIdentifier("thread-open-part-" + item.id.uuidString)
        }
      }
      .onGeometryChange(for: ThreadComposerVerticalSpan.self) { [listSpace] proxy in
        let frame = proxy.frame(in: .named(listSpace))
        return ThreadComposerVerticalSpan(minY: frame.minY, maxY: frame.maxY)
      } action: { span in
        geometryStore.rowSpans[item.id] = span
      }
      .onDisappear { geometryStore.clear(item.id) }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("thread-part-" + item.id.uuidString)
    }

    /// Where the part stands and its menu, at the end of the line above its text; the avatar
    /// beside it says who writes it.
    private var title: some View {
      ComposerThreadTitle {
        if confirmed != nil {
          StatusRow(tone: .success, Text("Posted")).fixedSize()
        } else if let partStatus {
          Text(partStatus).font(ReadingStyle.metadata).foregroundStyle(.secondary)
        }
        if confirmed == nil { menu }
      }
      .accessibilityLabel(Text("Part \(index + 1)"))
    }

    private var menu: some View {
      ReadingMenu {
        Button("Attachments and details", systemImage: "photo.on.rectangle", action: onEditDetails)
          .accessibilityIdentifier("thread-edit-part-" + item.id.uuidString)
        Button("Move up", systemImage: "arrow.up") { onMove(true) }
          .disabled(!canMoveUp)
          .accessibilityIdentifier("thread-move-up-" + item.id.uuidString)
        Button("Move down", systemImage: "arrow.down") { onMove(false) }
          .disabled(!canMoveDown)
          .accessibilityIdentifier("thread-move-down-" + item.id.uuidString)
        Divider()
        Button("Delete part", systemImage: "trash", role: .destructive, action: onRemove)
          .accessibilityIdentifier("thread-delete-part-" + item.id.uuidString)
      } label: {
        // `ComposerThreadTitle` keeps the line's height, so a full target adds none to it. A
        // hierarchical style would only fade the accent here.
        Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
          .foregroundStyle(Color.secondary)
          .minimumTapTarget(alignment: .trailing)
      }
      .disabled(!canEdit)
      .accessibilityIdentifier("thread-part-actions-" + item.id.uuidString)
    }

    private var attachments: some View {
      ScrollView(.horizontal) {
        HStack(spacing: ReadingStyle.columnSpacing) {
          ForEach(item.attachments) { attachment in
            Button(action: onEditDetails) {
              ComposerAttachmentTile(
                attachment: attachment, owner: model.owner, store: model.attachments)
            }
            .buttonStyle(.plain)
            .disabled(confirmed != nil || !canEdit)
            .accessibilityLabel(ComposerAttachmentDetail.title(attachment))
            .accessibilityIdentifier("thread-attachment-" + attachment.id.uuidString)
          }
        }
      }
      .scrollIndicators(.hidden)
    }
  }

  /// One post in an editor: the account's avatar beside the post, its text from the first line
  /// (no name line above it: the avatar says who is writing), and in a thread the timeline's
  /// conversation line from under the avatar to just above the next one's. The post editor, the
  /// thread editor and the editor for X drafts and scheduled posts all write in this column. A
  /// part's state and actions (`ComposerThreadTitle`) stand at the end of its first line.
  struct ComposerThreadColumn<Content: View, Accessory: View>: View {
    let owner: AccountRef
    /// A thread's parts are joined by the line; a single post stands alone.
    var connects = true
    /// The gap between the column's blocks; a thread part keeps its pieces close.
    var spacing: CGFloat? = nil
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let content: Content
    @Environment(\.readingAccount.composerAccount) private var account
    @Environment(\.readingDisplay.density) private var density

    var body: some View {
      let layout = ReadingLayout(density)
      HStack(alignment: .top, spacing: layout.columnSpacing) {
        ComposerAccountAvatar(account: account, owner: owner)
        VStack(alignment: .leading, spacing: spacing ?? layout.componentSpacing) { content }
          .frame(maxWidth: .infinity, alignment: .leading)
        accessory
      }
      .padding(.bottom, connects ? layout.moduleSpacing : 0)
      .overlay(alignment: .topLeading) {
        if connects {
          TimelineConversationLineSegment(dashed: false)
            .padding(.top, ReadingStyle.avatar + ReadingStyle.inlineGap)
            .padding(.bottom, ReadingStyle.inlineGap)
        }
      }
    }
  }

  extension ComposerThreadColumn where Accessory == EmptyView {
    init(
      owner: AccountRef, connects: Bool = true, spacing: CGFloat? = nil,
      @ViewBuilder content: () -> Content
    ) {
      self.init(
        owner: owner, connects: connects, spacing: spacing, accessory: { EmptyView() },
        content: content)
    }
  }

  /// A thread part's state and actions, at the end of its first line beside the text (on the
  /// editor's first line, past its top inset). The avatar beside the post says who writes it,
  /// so there is no name line.
  struct ComposerThreadTitle<Trailing: View>: View {
    @ViewBuilder let trailing: Trailing
    @Environment(\.readingDisplay.typography) private var typography

    var body: some View {
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.columnSpacing) {
        trailing
      }
      .fixedSize()
      // Centred on the text's first line.
      .frame(height: ComposerTextEditor.font(typography.bodySize).lineHeight)
      .padding(.top, ComposerEditorPlaceholder.textInset)
      .accessibilityElement(children: .combine)
    }
  }

  /// Where a thread's next post goes, as X shows it: a smaller avatar on the line and a prompt
  /// in the secondary colour, across the row.
  struct ComposerAddToThreadRow: View {
    let owner: AccountRef
    let action: () -> Void
    @Environment(\.readingAccount.composerAccount) private var account
    @Environment(\.readingDisplay) private var display

    var body: some View {
      Button(action: action) {
        HStack(spacing: ReadingLayout(display.density).columnSpacing) {
          ComposerAccountAvatar(account: account, owner: owner, size: ReadingStyle.smallAvatar)
            .frame(width: ReadingStyle.avatar)
          Text("Add to thread…").font(display.typography.body).foregroundStyle(.secondary)
          Spacer(minLength: 0)
        }
        .frame(minHeight: ReadingStyle.minimumTap)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
    }
  }

  /// Plain post text in the post editor's own editor and placeholder, for an editor that has no
  /// mention suggestions (an X draft or scheduled post and its thread).
  struct ComposerPlainTextEditor: View {
    @Binding var text: String
    let identifier: String
    /// Whose post this is, for the editor's spoken label.
    let owner: AccountRef
    var focusesOnAppear = false
    var focusChanged: ((Bool) -> Void)? = nil
    @State private var selection = TextOffsets(0, 0)
    @State private var isComposing = false
    @Environment(\.readingDisplay.typography) private var typography
    @Environment(\.readingAccount.composerAccount) private var account

    var body: some View {
      ComposerTextEditor(
        text: $text, selection: $selection, isComposing: $isComposing,
        focusChanged: focusChanged, tracksCaret: false,
        maximumHeight: ComposerTextEditor.maximumHeight(bodySize: typography.bodySize),
        focusesOnAppear: focusesOnAppear, identifier: identifier,
        spokenLabel: ComposerAccount.spokenLabel(account, owner: owner)
      )
      .overlay(alignment: .topLeading) {
        if text.isEmpty { ComposerEditorPlaceholder(title: "What would you like to share?") }
      }
    }
  }

  /// A part's text in the post editor's own editor: the post text size, @ and # in the accent,
  /// and the same mention and topic suggestions, listed under the text.
  struct ThreadPartEditor: View {
    let model: ThreadComposerModel
    let itemID: UUID
    let enabled: Bool
    let focusRequest: UInt64
    let focusChanged: (Bool) -> Void
    @State private var selection = TextOffsets(0, 0)
    @State private var isComposing = false
    @State private var replacement: ComposerEditorReplacement?
    /// The text the editor itself holds. The part can also change outside it (its details
    /// editor, a restored draft); that text has to be put into the native editor, or the next
    /// key would write the editor's old text over it.
    private final class EditorText { var value: String? }
    @State private var editorText = EditorText()
    @State private var mentions: ComposerMentionsModel
    @Environment(\.readingDisplay.typography) private var typography
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.readingAccount.composerAccount) private var account

    init(
      model: ThreadComposerModel, itemID: UUID, enabled: Bool, focusRequest: UInt64,
      focusChanged: @escaping (Bool) -> Void
    ) {
      self.model = model
      self.itemID = itemID
      self.enabled = enabled
      self.focusRequest = focusRequest
      self.focusChanged = focusChanged
      _mentions = State(
        initialValue: ComposerMentionsModel(source: model.mentions, owner: model.owner))
    }

    var body: some View {
      let text = model.text(for: itemID)
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        ComposerTextEditor(
          text: Binding(
            get: { model.text(for: itemID) },
            set: {
              editorText.value = $0
              model[partText: itemID] = $0
            }), selection: $selection,
          isComposing: Binding(
            get: { isComposing },
            set: { value in
              isComposing = value
              model.setComposing(value, part: itemID)
            }),
          replacement: replacement, focusChanged: focusChanged, tracksCaret: false,
          maximumHeight: ComposerTextEditor.maximumHeight(bodySize: typography.bodySize),
          focusesOnAppear: false, focusRequest: focusRequest,
          identifier: "thread-text-" + itemID.uuidString,
          spokenLabel: ComposerAccount.spokenLabel(account, owner: model.owner)
        )
        .overlay(alignment: .topLeading) {
          if text.isEmpty { ComposerEditorPlaceholder(title: "What would you like to share?") }
        }
        .disabled(!enabled)
        .reportComposerFrame("thread-text-" + itemID.uuidString)
        if !mentions.candidates.isEmpty {
          ComposerSuggestionsList(
            candidates: mentions.candidates, floating: false, select: select
          )
          .transition(ReadingStyle.insertion(reduced: reduceMotion, anchor: .top))
        }
      }
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: mentions.candidates.isEmpty)
      .onAppear {
        if editorText.value == nil { editorText.value = text } else { adoptOutsideText(text) }
      }
      .onChange(of: text) {
        adoptOutsideText(text)
        update()
      }
      .onChange(of: selection) { update() }
      .onChange(of: isComposing) { update() }
      .onDisappear {
        mentions.cancel()
        if isComposing {
          isComposing = false
          model.setComposing(false, part: itemID)
        }
      }
    }

    private func adoptOutsideText(_ text: String) {
      guard text != editorText.value else { return }
      editorText.value = text
      let end = text.utf16.count
      selection = TextOffsets(end, end)
      replacement = ComposerEditorReplacement(text: text, selection: selection)
    }

    private func update() {
      mentions.update(
        text: model.text(for: itemID), selection: selection, isComposing: isComposing)
    }

    private func select(_ candidate: ComposerCandidate) {
      let current = model.text(for: itemID)
      let edit: ComposerTextEdit?
      switch candidate {
      case .person(let person):
        guard let query = mentions.query else { return }
        edit = ComposerText.completing(
          query, username: person.username, in: current, selection: selection)
      case .topic(let topic):
        guard let query = mentions.hashtag else { return }
        edit = ComposerText.completing(query, topic: topic, in: current, selection: selection)
      }
      guard let edit else { return }
      editorText.value = edit.text
      model[partText: itemID] = edit.text
      selection = edit.selection
      replacement = ComposerEditorReplacement(
        text: edit.text, selection: edit.selection, restoreFocus: true)
      mentions.completed(text: edit.text, selection: edit.selection)
    }
  }
#endif
