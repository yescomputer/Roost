#if canImport(UIKit)
  import CoreTransferable
  import Foundation
  import Observation
  import PhotosUI
  import RoostAppleBridges
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import RoostPlatform
  import RoostText
  import SwiftUI
  import UIKit
  import UniformTypeIdentifiers

  /// A picked photo or video, moved out of the picker's temporary location before the picker
  /// takes it back; the composer then copies it into the account's attachment directory.
  nonisolated struct PickedMedia: Transferable, Sendable {
    let url: URL
    let contentType: String?

    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(importedContentType: .image) { try await copy($0.file) }
      FileRepresentation(importedContentType: .movie) { try await copy($0.file) }
    }

    @concurrent private static func copy(_ file: URL) async throws -> PickedMedia {
      try Task.checkCancellation()
      let target = FileManager.default.temporaryDirectory.appendingPathComponent(
        "roost-picked-\(UUID().uuidString)"
      ).appendingPathExtension(file.pathExtension)
      do {
        try FileManager.default.copyItem(at: file, to: target)
        try Task.checkCancellation()
      } catch {
        try? FileManager.default.removeItem(at: target)
        throw error
      }
      return PickedMedia(
        url: target, contentType: UTType(filenameExtension: file.pathExtension)?.preferredMIMEType)
    }
  }

  struct ComposerChoicePhotoPreview: Identifiable {
    let id: UUID
    let url: URL
    let label: String
  }

  @MainActor @Observable final class ComposerPresentation: Identifiable {
    let id = UUID()
    var model: ComposerModel
    var remote: UnsentPost?
    init(model: ComposerModel) { self.model = model }
  }

  /// A snapshot of the account visible in the shell; editors reject another owner's snapshot.
  struct ComposerAccount {
    let owner: AccountRef
    let name: String
    let username: String?
    let picture: CGImage?
  }

  struct ComposerPrimaryActionLabel: View {
    let title: LocalizedStringKey
    var body: some View {
      ZStack {
        Text("Schedule").hidden()
        Text("Continue").hidden()
        Text(title)
      }.fixedSize().frame(minWidth: 45, minHeight: 32)
    }
  }

  struct ComposerRemainingCount: View {
    let remaining: Int
    let identifier: String
    var body: some View {
      Group {
        if remaining >= 0 {
          Text("\(remaining) left")
        } else {
          Text("\(-remaining) over")
        }
      }
      .font(.caption.monospacedDigit()).foregroundStyle(remaining < 0 ? Color.red : Color.primary)
      .contentTransition(.numericText(value: Double(remaining)))
      .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: remaining)
      .accessibilityIdentifier(identifier)
    }
    @Environment(\.accessibilityReduceMotion) var reduceMotion
  }

  /// The post editor's count reads the text on its own, so typing redraws the count and not
  /// the whole editor.
  struct ComposerToolsRemainingCount: View {
    let model: ComposerModel
    var body: some View {
      ComposerRemainingCount(remaining: model.remaining, identifier: "composer-remaining")
        .inEditorTools()
    }
  }

  /// A new post that only has text can grow into a thread where it is being written. Posts
  /// with media, a poll, options or a saved draft keep their own editor. Its own view, so only
  /// it follows the text.
  struct ComposerContinueAsThreadButton: View {
    let model: ComposerModel
    /// Secondary in the folded insert menu, an icon in the regular tools.
    let inMenu: Bool
    let action: (String) -> Void

    var body: some View {
      if canContinue {
        if inMenu {
          Button("Continue as Thread", systemImage: "plus.bubble") { action(model.text) }
            .accessibilityIdentifier("composer-continue-thread")
        } else {
          Button {
            action(model.text)
          } label: {
            Label("Continue as Thread", systemImage: "plus.bubble").labelStyle(.iconOnly)
              .minimumTapTarget()
          }
          .accessibilityIdentifier("composer-continue-thread")
          .accessibilityShowsLargeContentViewer()
        }
      }
    }

    var canContinue: Bool {
      !model.isThreadItem && model.target == .newPost
        && model.draft.revision == nil && model.attachments.isEmpty && model.poll == nil
        && model.options.isDefault && model.scheduleDate == nil && model.videoSource == nil
        && model.postState == .idle
        && !model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  /// Save here, move the post to X's drafts, or switch to another draft. Whether a draft can be
  /// saved depends on the text, so the menu reads it instead of the editor.
  struct ComposerDraftMenu: View {
    let model: ComposerModel
    let unsent: UnsentPostsModel?
    let openAnotherDraft: (() -> Void)?
    let movedToX: () -> Void

    var body: some View {
      Menu {
        // Inside a menu section the items lose their identifiers; a divider groups them.
        Button {
          Task { await model.save() }
        } label: {
          Label("Save draft", systemImage: "tray.and.arrow.down")
          // A local draft keeps the post, not the time it was going to be scheduled for.
          if model.scheduleDate != nil { Text("The schedule isn’t saved with the draft.") }
        }
        .disabled(!model.canSave || model.postState == .posting)
        .accessibilityIdentifier("composer-save")
        if let unsent { moveToXButton(unsent) }
        if let openAnotherDraft {
          Divider()
          Button("Open another draft", systemImage: "doc.text", action: openAnotherDraft)
            .disabled(!model.canSwitchDrafts)
            .accessibilityIdentifier("composer-open-drafts")
        }
      } label: {
        Text("Drafts").composerToolLabel()
      }
      .labelStyle(.titleAndIcon)
      .accessibilityShowsLargeContentViewer()
      .accessibilityIdentifier("composer-drafts")
    }

    /// Saves the post as an X draft; the item says why when this post cannot be one.
    func moveToXButton(_ unsent: UnsentPostsModel) -> some View {
      let eligibility = UnsentEligibility.local(model.unsentCandidate, scheduled: false)
      return Button {
        Task { if await model.moveToX(using: unsent, at: nil) { movedToX() } }
      } label: {
        // A second text is the menu item's subtitle.
        Label("Move to X Drafts", systemImage: "icloud.and.arrow.up")
        if eligibility != .supported { Text(eligibility.explanation()) }
      }
      .disabled(
        !model.canSave || eligibility != .supported || unsent.busy
          || unsent.owner != model.owner
      )
      .accessibilityIdentifier("composer-save-to-x")
    }
  }

  /// Done for a thread part; whether it can save follows the text, so only this button does.
  struct ComposerPartDoneButton: View {
    let model: ComposerModel
    let done: () -> Void
    var body: some View {
      ModalDoneButton(action: done)
        .disabled(!model.canSave || model.postState == .posting)
        .accessibilityIdentifier("composer-part-done")
    }
  }

  /// Keeps the mention and hashtag suggestions in step with the text and caret. The observers
  /// live here so a keystroke or caret move does not re-run the editor's body.
  struct ComposerMentionSync: ViewModifier {
    let model: ComposerModel
    @Binding var selection: TextOffsets
    @Binding var isComposing: Bool
    let update: () -> Void

    func body(content: Content) -> some View {
      content
        .onChange(of: model.text) { update() }
        .onChange(of: selection) { update() }
        .onChange(of: isComposing) { update() }
    }
  }

  /// Swiping the sheet away is refused while closing would need a prompt; that depends on the
  /// text, so it is observed here rather than by the editor.
  struct ComposerDismissLock: ViewModifier {
    let model: ComposerModel
    func body(content: Content) -> some View {
      content.interactiveDismissDisabled(
        model.needsCloseConfirmation || model.saveState == .saving || model.importing
          || model.selectingAttachments || model.sendDelay.locksEditing)
    }
  }

  /// Confirmation alert shown when closing a draft or thread part with unsaved edits.
  /// Evaluating its actions reads `model.canSave` (which depends on `model.text`), so isolating
  /// it here keeps keystrokes from redrawing `ComposerView.body`.
  struct ComposerCloseConfirmation: ViewModifier {
    let model: ComposerModel
    @Binding var isPresented: Bool
    let onDraftSaved: (() -> Void)?
    let dismiss: () -> Void

    func body(content: Content) -> some View {
      content.alert(
        model.isThreadItem ? "Save this part?" : "Save this draft?",
        isPresented: $isPresented
      ) {
        Button(model.isThreadItem ? "Save part" : "Save draft") {
          Task {
            if await model.save() {
              if !model.isThreadItem { onDraftSaved?() }
              dismiss()
            }
          }
        }
        .disabled(!model.canSave)
        // A post that was never saved has no earlier version to go back to.
        Button(
          model.isThreadItem || model.draft.revision != nil
            ? "Discard changes" : "Discard post",
          role: .destructive
        ) {
          model.abandonChanges()
          dismiss()
        }
        .accessibilityIdentifier("composer-discard")
        Button("Keep editing", role: .cancel) {}
      } message: {
        if model.scheduleDate != nil, !model.isThreadItem {
          Text("The schedule isn’t saved with the draft.")
        }
      }
    }
  }

  struct ComposerView: View {
    @Environment(\.readingServices.preferences) var preferences
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var postConfirmation: ActionConfirmation
    @Environment(\.dismiss) var dismiss
    @Environment(\.readingAccount.composerAccount) var account
    @Environment(\.dynamicTypeSize) var dynamicType
    @Environment(\.verticalSizeClass) var verticalSizeClass
    let model: ComposerModel
    let onConfirmed: (DraftTarget, PostIdentity) -> Void
    @State var editingSavedDraft: Bool
    @FocusState var focusedALT: UUID?
    @FocusState var focusedPollChoice: UUID?
    @State var expandedAttachments: Set<UUID> = []
    @State var reportedPost: PostIdentity?
    @State var picked: [PhotosPickerItem] = []
    @State var pickingPhotos = false
    @State var pickingFiles = false
    @State var choiceImageTarget: UUID?
    @State var choicePhotoPreview: ComposerChoicePhotoPreview?
    @State var mediaEditRequest: ComposerMediaEditRequest?
    @State var importingTask: Task<Void, Never>?
    @State var draftPicker: ComposerDraftPickerModel?
    @State var draftChoice: ComposerDraftSelection?
    let onDraftSelected: ((ComposerDraftSelection) -> Void)?
    @State var choosingDestination = false
    @State var confirmingClose = false
    @State var confirmingStopSend = false
    @State var confirmingNotSent = false
    @State var reviewedAttempt: UUID?
    @State var reviewingProfile = false
    @State var selection = TextOffsets(0, 0)
    @State var isComposing = false
    @State var editorFocused = false
    @State var editorReplacement: ComposerEditorReplacement?
    /// Where the caret and the editor are; read only to place suggestions.
    @State var caret = ComposerCaretTracking()
    /// Advances when the caret or editor moves while suggestions show, so only then does a
    /// caret move or a scroll redraw the editor.
    @State var caretRevision: UInt64 = 0
    @Namespace var composerViewportSpace
    @State var visible = false
    @State var mentions: ComposerMentionsModel
    @State var gifs: GifSearchModel
    @State var tagModel: PhotoTagModel
    @State var showingGifPicker = false
    /// Set once the body has scrolled under the account header, observed only by the hairline.
    @State private var scrollEdge = ComposerScrollEdgeState()
    @State var tagging: UUID?
    let unsent: UnsentPostsModel?
    let gifImages: (any ImageLoading)?
    let mediaEnvironment: MediaEnvironment
    let onReviewProfile: (() -> Void)?
    /// Called after the close prompt saved the draft, so the tab can confirm it once the editor
    /// is gone.
    let onDraftSaved: (() -> Void)?
    /// Hands a new, never-saved text post to the thread editor as its first part.
    let onContinueAsThread: ((String) -> Void)?

    init(
      model: ComposerModel, gifImages: (any ImageLoading)? = nil, unsent: UnsentPostsModel? = nil,
      mediaEnvironment: MediaEnvironment = MediaEnvironment(
        isExpensive: false, isConstrained: false, isLowPower: false),
      onDraftSelected: ((ComposerDraftSelection) -> Void)? = nil,
      onReviewProfile: (() -> Void)? = nil,
      onDraftSaved: (() -> Void)? = nil,
      onContinueAsThread: ((String) -> Void)? = nil,
      onConfirmed: @escaping (DraftTarget, PostIdentity) -> Void = { _, _ in }
    ) {
      self.model = model
      _postConfirmation = State(initialValue: ActionConfirmation(owner: model.owner))
      self.unsent = unsent
      self.gifImages = gifImages
      self.mediaEnvironment = mediaEnvironment
      _editingSavedDraft = State(initialValue: model.draft.revision != nil)
      self.onConfirmed = onConfirmed
      self.onDraftSelected = onDraftSelected
      self.onReviewProfile = onReviewProfile
      self.onDraftSaved = onDraftSaved
      self.onContinueAsThread = onContinueAsThread
      mentions = ComposerMentionsModel(
        source: model.mentionSource, typeahead: model.typeaheadSource, owner: model.owner)
      gifs = GifSearchModel(source: model.gifSource, owner: model.owner)
      tagModel = PhotoTagModel(source: model.typeaheadSource, owner: model.owner)
    }

    var body: some View {
      pickerLifecycle(presentationLifecycle(navigation))
    }

    func composerSections(viewport: CGSize, showsInlineSuggestions: Bool) -> some View {
      VStack(alignment: .leading, spacing: 12) {
        Group {
          ComposerDestinationButton(model: model) { choosingDestination = true }
            .font(ReadingStyle.metadata).labelStyle(.titleOnly)
          if !isQuoting { ComposerTargetSection(model: model) }
          ComposerTextSection(
            model: model, mentions: mentions, selection: $selection, isComposing: $isComposing,
            replacement: $editorReplacement,
            placeholder: placeholder,
            height: min(
              viewport.height,
              max(
                44,
                max(
                  UIFont.preferredFont(forTextStyle: .body).lineHeight + 16,
                  min(240, viewport.height - 32)))),
            viewportSpace: composerViewportSpace,
            showsInlineSuggestions: showsInlineSuggestions,
            focusChanged: { editorFocused = $0 },
            caretRectChanged: { rect in
              caret.rectInEditor = rect
              if !mentions.candidates.isEmpty { caretRevision &+= 1 }
            },
            editorFrameChanged: { frame in
              caret.editorFrameInViewport = frame
              if !mentions.candidates.isEmpty { caretRevision &+= 1 }
            },
            selectSuggestion: { selectSuggestion($0) },
            importImages: { importPastedOrDroppedImages($0) }
          )
          if isQuoting { ComposerTargetSection(model: model) }
          CommunityComposeStatus(model: model)
          if !model.isThreadItem && (model.target == .newPost || model.poll != nil) {
            ComposerPollSection(
              model: model,
              focusedChoice: $focusedPollChoice,
              chooseImage: { id, source in
                guard model.beginPollChoiceImageSelection(id) else { return }
                choiceImageTarget = id
                switch source {
                case .photos: pickingPhotos = true
                case .files: pickingFiles = true
                }
              },
              previewImage: { id, url, label in
                choicePhotoPreview = ComposerChoicePhotoPreview(id: id, url: url, label: label)
              })
          }
          Section {
            ForEach(model.attachments) { attachment in
              ComposerAttachmentRowView(
                model: model, attachment: attachment,
                tag: { tagging = $0 },
                expanded: Binding(
                  get: { expandedAttachments.contains(attachment.id) },
                  set: { expanded in
                    if expanded {
                      expandedAttachments.insert(attachment.id)
                    } else {
                      expandedAttachments.remove(attachment.id)
                    }
                  }), focusedALT: $focusedALT,
                edit: { mediaEditRequest = model.beginMediaEdit($0) },
                retryUpload: { requestPost() }
              )
              .id(attachment.id)
              // SwiftUI exempts `AnyTransition.opacity` from isolation checking; it is immutable.
              .transition(
                unsafe reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
            }
            ComposerImportFeedback(model: model) {
              importingTask?.cancel()
              importingTask = nil
              model.cancelAttachmentImport()
            }
          }
          .disabled(
            model.postState == .posting || model.mediaIntentLocked || model.checkingPublication
          )
          // A new attachment settles into place instead of appearing at once.
          .animation(
            reduceMotion ? nil : .spring(duration: 0.3), value: model.attachments.map(\.id))
          if let source = model.videoSource {
            ComposerVideoSourceRow(model: model, source: source)
          }
          if model.remoteGif != nil {
            ComposerGifDescription(model: model)
          }
          ComposerOptionsSection(model: model, unsent: model.isThreadItem ? nil : unsent)
          if let unsent, !model.isThreadItem {
            UnsentComposerSection(composer: model, model: unsent)
          }
        }.disabled(model.sendDelay.locksEditing)
        attachmentStatus
        if model.isThreadItem {
          Text("Tap Done to save this part and return to the thread.")
            .font(.footnote).foregroundStyle(.secondary)
            .accessibilityIdentifier("composer-thread-save-only")
        }
      }.padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, 12)
        .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading).frame(maxWidth: .infinity)
    }

    var editorContent: some View {
      VStack(spacing: 0) {
        if !compactAccountIdentity {
          accountHeader.padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, 8)
            .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Text scrolled under the header stops at a hairline instead of a hard cut.
            .overlay(alignment: .bottom) { ComposerHeaderDivider(scrollEdge: scrollEdge) }
        }
        if showsStatus || model.postState == .posting {
          ComposerFeedback { publicationFeedback }
        }
        ScrollViewReader { proxy in
          GeometryReader { geometry in
            let suggestionsEnabled =
              !mentions.candidates.isEmpty && !model.sendDelay.locksEditing
              && model.postState != .posting && !model.mediaIntentLocked
              && !model.checkingPublication
            let caretInViewport: CGRect? = {
              // Read the revision only while suggestions show: then a caret move places them.
              guard suggestionsEnabled else { return nil }
              _ = caretRevision
              let frame = caret.editorFrameInViewport
              guard let rect = caret.rectInEditor, frame.height > 0 else { return nil }
              return rect.offsetBy(dx: frame.minX, dy: frame.minY)
            }()
            let suggestionPlacement: ComposerSuggestionPlacement =
              suggestionsEnabled
              ? ComposerSuggestionLayout.resolve(
                viewportSize: geometry.size,
                caretRectInViewport: caretInViewport,
                candidateCount: mentions.candidates.count,
                isAccessibilitySize: dynamicType.isAccessibilitySize)
              : .inlineFallback
            ScrollView {
              composerSections(
                viewport: geometry.size,
                showsInlineSuggestions: suggestionsEnabled
                  && suggestionPlacement == .inlineFallback)
            }
            .coordinateSpace(name: composerViewportSpace)
            .overlay(alignment: .topLeading) {
              if suggestionsEnabled, case .anchored(let frame, _) = suggestionPlacement {
                ComposerSuggestionsList(
                  candidates: mentions.candidates, floating: true,
                  select: { selectSuggestion($0) }
                )
                .frame(width: frame.width, height: frame.height, alignment: .topLeading)
                .offset(x: frame.minX, y: frame.minY)
                .zIndex(2)
              }
            }
            .accessibilityIdentifier("composer-scroll")
            .scrollDismissesKeyboard(.immediately)
            .onScrollGeometryChange(for: Bool.self) {
              $0.contentOffset.y + $0.contentInsets.top > 1
            } action: { _, scrolled in
              if scrollEdge.scrolledUnderHeader != scrolled {
                scrollEdge.scrolledUnderHeader = scrolled
              }
            }
            .onChange(of: editorFocused) {
              if editorFocused {
                proxy.scrollTo("composer-body")
              }
            }
            // A focused description, with its count, stays above the tools while the keyboard
            // or its own height changes.
            .onChange(of: focusedALT) {
              if let focusedALT {
                scrollToDescription(focusedALT, proxy: proxy)
              }
            }
            .onChange(
              of: focusedALT.flatMap { id in
                model.attachments.first { $0.id == id }?.altText?.count
              }
            ) {
              if let focusedALT { proxy.scrollTo(ComposerAttachmentRowView.altAnchor(focusedALT)) }
            }
            .onChange(of: model.attachments.map(\.id)) { previous, current in
              if current.contains(where: { !previous.contains($0) }) {
                proxy.scrollTo("composer-body", anchor: .top)
              }
            }
            .onChange(of: geometry.size) {
              if let focusedPollChoice {
                proxy.scrollTo(focusedPollChoice, anchor: .top)
              } else if let focusedALT {
                proxy.scrollTo(ComposerAttachmentRowView.altAnchor(focusedALT))
              } else if editorFocused {
                proxy.scrollTo("composer-body")
              }
            }
            .onChange(of: dynamicType) {
              if editorFocused { proxy.scrollTo("composer-body") }
            }
            .onChange(of: model.poll != nil) {
              if model.poll != nil { proxy.scrollTo("composer-body", anchor: .top) }
            }
          }
        }
        if model.sendDelay.showsFeedback {
          VStack(alignment: .leading, spacing: 6) {
            if !model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
              Text(model.text).lineLimit(2).font(.footnote)
                .accessibilityIdentifier("send-delay-body-preview")
            }
            SendDelayControls(controller: model.sendDelay)
          }
          .composerSendDelayBar()
        } else {
          editorTools
        }
      }
    }

    /// A sibling reserves its actual height before measuring the scrolling editor, including
    /// keyboard and Dynamic Type changes; scroll content insets are not a second height budget.
    var editorTools: some View {
      Group {
        if verticalSizeClass == .compact || dynamicType.isAccessibilitySize {
          compactTools
        } else {
          ViewThatFits(in: .horizontal) {
            regularTools
            compactTools
          }
        }
      }
      .composerToolCapsule(identifier: "composer-insert-tools")
      .disabled(model.sendDelay.locksEditing)
    }

    var isQuoting: Bool {
      if case .quote = model.target { return true }
      return false
    }

    /// Poll and GIF stay in place once a poll is added, only disabled, so the tools don't move.
    var showsPollTool: Bool { !model.isThreadItem && model.target == .newPost }

    var compactTools: some View {
      HStack(spacing: 12) {
        Menu {
          attachmentControls.labelStyle(.titleAndIcon)
          if showsPollTool {
            Button("Add poll", systemImage: "chart.bar.xaxis", action: addPoll)
              .disabled(!model.canAddPoll).accessibilityIdentifier("composer-add-poll")
          }
          // Secondary here: a narrow bar keeps its room for the count and Drafts.
          if let onContinueAsThread {
            ComposerContinueAsThreadButton(model: model, inMenu: true, action: onContinueAsThread)
          }
        } label: {
          Label("Add attachments", systemImage: "plus.circle")
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .labelStyle(.iconOnly).accessibilityIdentifier("composer-add-menu")
        .accessibilityShowsLargeContentViewer()
        Spacer(minLength: 0)
        if showsCharacterCount { ComposerToolsRemainingCount(model: model) }
        draftMenu
      }
    }
    var regularTools: some View {
      HStack(spacing: 8) {
        attachmentControls
        if showsPollTool {
          Button {
            addPoll()
          } label: {
            Label("Add poll", systemImage: "chart.bar.xaxis")
              .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
          }.disabled(!model.canAddPoll).accessibilityIdentifier("composer-add-poll")
            .accessibilityShowsLargeContentViewer()
        }
        if let onContinueAsThread {
          ComposerContinueAsThreadButton(model: model, inMenu: false, action: onContinueAsThread)
        }
        Spacer(minLength: 0)
        if showsCharacterCount { ComposerToolsRemainingCount(model: model) }
        draftMenu
      }.labelStyle(.iconOnly)
    }

    /// Every draft action in one place: save here, move the post to X's drafts, or switch to
    /// another draft. A part of a thread saves with Done instead.
    @ViewBuilder var draftMenu: some View {
      if !model.isThreadItem {
        ComposerDraftMenu(
          model: model, unsent: unsent,
          openAnotherDraft: onDraftSelected == nil ? nil : { openDraftPicker() },
          movedToX: { dismiss() })
      }
    }

    var showsCharacterCount: Bool {
      model.publishingAvailable || model.isThreadItem
    }
    func addPoll() {
      guard model.canAddPoll else { return }
      model.addPoll()
    }

    func openDraftPicker() {
      guard model.canSwitchDrafts else { return }
      let read: (@Sendable () async throws -> [UnsentPost])?
      if let unsent, unsent.owner == model.owner {
        let coordinator = unsent.coordinator
        let owner = model.owner
        read = { try await coordinator.read(.draft, owner: owner) }
      } else {
        read = nil
      }
      draftChoice = nil
      draftPicker = model.draftPicker(readRemote: read)
    }
    func scrollToDescription(_ id: UUID, proxy: ScrollViewProxy) {
      Task { @MainActor in
        // After the keyboard has started to rise, so the field lands above it.
        try? await Task.sleep(for: .milliseconds(250))
        guard focusedALT == id else { return }
        withAnimation(reduceMotion ? nil : .default) {
          proxy.scrollTo(ComposerAttachmentRowView.altAnchor(id))
        }
      }
    }

    var navigation: some View {
      NavigationStack {
        editorContent
          .modifier(
            ComposerMentionSync(
              model: model, selection: $selection, isComposing: $isComposing,
              update: { updateMentions() })
          )
          .onChange(of: model.postState) { dismissConfirmedPost() }
          .onAppear { visible = true }
          .onDisappear {
            visible = false
            importingTask?.cancel()
            importingTask = nil
            model.cancelAttachmentImport()
            mentions.cancel()
          }
          .modifier(ActionConfirmationPresenter(confirmation: postConfirmation, owner: model.owner))
          .modifier(SendDelayLifecycle(controller: model.sendDelay, owner: model.owner))
          .navigationTitle(title)
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            if compactAccountIdentity {
              ToolbarItem(placement: .principal) { compactAccountHeader }
            }
            ToolbarItem(placement: .cancellationAction) {
              closeButton.accessibilityIdentifier(
                "composer-close"
              ).disabled(
                model.importing || model.selectingAttachments || model.sendDelay.phase == .saving)
            }
            if model.isThreadItem {
              ToolbarItem(placement: .confirmationAction) {
                ComposerPartDoneButton(model: model) {
                  Task { if await model.save() { dismiss() } }
                }
              }
            } else if model.publishingAvailable {
              ToolbarItem(placement: .confirmationAction) {
                // Only a scheduled time goes stale, so only then does the button tick.
                TimelineView(ScheduleCheckTimeline(active: model.scheduleDate != nil)) { _ in
                  Button(model.scheduleDate == nil ? postTitle : "Schedule") {
                    switch model.primaryAction {
                    case .post: requestPost()
                    case .schedule(let date):
                      guard let unsent, !unsent.busy, model.canSchedule() else { return }
                      Task { if await model.moveToX(using: unsent, at: date) { dismiss() } }
                    }
                  }
                  .disabled(
                    model.scheduleDate == nil
                      ? !model.canPost || model.sendDelay.locksEditing
                      : unsent?.owner != model.owner || unsent?.busy != false
                        || !model.canSchedule()
                  )
                  .primaryConfirmation()
                  .keyboardShortcut(.return, modifiers: .command)
                  .accessibilityIdentifier("composer-post")
                }
              }
            }
          }

          .modifier(
            ComposerCloseConfirmation(
              model: model, isPresented: $confirmingClose, onDraftSaved: onDraftSaved,
              dismiss: { dismiss() })
          )
          .alert("Confirm this post was not sent?", isPresented: $confirmingNotSent) {
            Button("I checked: not sent") {
              let attempt = reviewedAttempt
              Task {
                guard let attempt, model.publication?.publicationAttempt == attempt,
                  model.outcomeIsUnknown
                else { return }
                await model.acknowledgePostReview()
              }
            }.accessibilityIdentifier("composer-confirm-unsent-accept")
            Button("Keep checking", role: .cancel) {}
          } message: {
            Text(
              "Check your profile first. Sending again after a mistaken confirmation can create a duplicate."
            )
          }
      }
    }

  }

  /// The caret's and the editor's latest frames. Not observed: they change with every caret
  /// move and scroll, and matter only while suggestions are placed beside the caret.
  @MainActor final class ComposerCaretTracking {
    var rectInEditor: CGRect?
    var editorFrameInViewport: CGRect = .zero
  }

  /// Holds the header-hairline scroll edge off `ComposerView`'s `@State`, so crossing the 1 pt
  /// threshold redraws only the hairline overlay instead of the whole editor.
  @MainActor @Observable final class ComposerScrollEdgeState {
    var scrolledUnderHeader = false
  }

  private struct ComposerHeaderDivider: View {
    let scrollEdge: ComposerScrollEdgeState
    var body: some View {
      if scrollEdge.scrolledUnderHeader { Divider() }
    }
  }

  /// Every second while a scheduled time can go stale; otherwise one entry, so a draft without
  /// a schedule is not redrawn each second.
  struct ScheduleCheckTimeline: TimelineSchedule {
    let active: Bool
    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
      guard active else { return AnyIterator([startDate].makeIterator()) }
      var next = startDate
      return AnyIterator {
        defer { next += 1 }
        return next
      }
    }
  }
#endif
