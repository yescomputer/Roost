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
    /// The tab whose New post button opened the editor, which it grows out of.
    let composeButton: AppTab?
    init(model: ComposerModel, composeButton: AppTab? = nil) {
      self.model = model
      self.composeButton = composeButton
    }
  }

  /// A snapshot of the account visible in the shell; editors reject another owner's snapshot.
  struct ComposerAccount {
    let owner: AccountRef
    let name: String
    let username: String?
    let picture: CGImage?
  }

  /// An editor's primary action in the bar: one word ("Publish", "Reply", "Schedule",
  /// "Continue"), in a width that fits each of them, so switching between them never moves it.
  struct ComposerPrimaryActionLabel: View {
    let title: LocalizedStringKey
    var body: some View {
      ZStack {
        Text("Publish").hidden()
        Text("Reply").hidden()
        Text("Schedule").hidden()
        Text("Continue").hidden()
        // Post and Schedule fade into each other in the width kept for the longest.
        Text(title).contentTransition(.opacity).animation(ReadingStyle.fade, value: title)
      }.fixedSize()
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
    @Environment(\.readingDisplay) var display
    let model: ComposerModel
    let onConfirmed: (DraftTarget, PostIdentity) -> Void
    @State var editingSavedDraft: Bool
    @FocusState var focusedPollChoice: UUID?
    @State var attachmentDetail: ComposerAttachmentDetailRequest?
    @State var reportedPost: PostIdentity?
    @State var picked: [PhotosPickerItem] = []
    @State var pickingPhotos = false
    @State var pickingFiles = false
    @State var choiceImageTarget: UUID?
    @State var choicePhotoPreview: ComposerChoicePhotoPreview?
    @State var importingTask: Task<Void, Never>?
    @State var draftPicker: ComposerDraftPickerModel?
    @State var draftChoice: ComposerDraftSelection?
    let onDraftSelected: ((ComposerDraftSelection) -> Void)?
    @State var choosingDestination = false
    @State var confirmingClose = false
    /// Closing waits for the keyboard to fall (`dismissClearOfKeyboard`).
    @State var closing = false
    /// The editor grows out of a New post button and shrinks back into it
    /// (`ComposeButtonZoom`): the keyboard rises once it has grown and falls before it shrinks.
    let zoomsFromButton: Bool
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
    let unsent: UnsentPostsModel?
    /// The account's images, for the avatar and media of the post answered or quoted.
    let images: (any ImageLoading)?
    let gifImages: (any ImageLoading)?
    let mediaEnvironment: MediaEnvironment
    let onReviewProfile: (() -> Void)?
    /// Called after the close prompt saved the draft, so the tab can confirm it once the editor
    /// is gone.
    let onDraftSaved: (() -> Void)?
    /// Hands a new, never-saved post (text and/or compatible attachments) to the thread editor as
    /// its first part.
    let onContinueAsThread: (() -> Void)?

    init(
      model: ComposerModel, zoomsFromButton: Bool = false, images: (any ImageLoading)? = nil,
      gifImages: (any ImageLoading)? = nil, unsent: UnsentPostsModel? = nil,
      mediaEnvironment: MediaEnvironment = MediaEnvironment(
        isExpensive: false, isConstrained: false, isLowPower: false),
      onDraftSelected: ((ComposerDraftSelection) -> Void)? = nil,
      onReviewProfile: (() -> Void)? = nil,
      onDraftSaved: (() -> Void)? = nil,
      onContinueAsThread: (() -> Void)? = nil,
      onConfirmed: @escaping (DraftTarget, PostIdentity) -> Void = { _, _ in }
    ) {
      self.model = model
      self.zoomsFromButton = zoomsFromButton
      _postConfirmation = State(initialValue: ActionConfirmation(owner: model.owner))
      self.unsent = unsent
      self.images = images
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

    func composerSections(
      viewport: CGSize, showsInlineSuggestions: Bool, tracksCaret: Bool, caretTrackingToken: UInt64
    ) -> some View {
      let bodyLine = ComposerTextEditor.font(display.typography.bodySize).lineHeight
      return VStack(alignment: .leading, spacing: ReadingLayout(display.density).moduleSpacing) {
        Group {
          if isReplying {
            ComposerReplyHeader(
              context: model.context, account: account, owner: model.owner, images: images,
              environment: mediaEnvironment)
          }
          ComposerDestinationButton(model: model) { choosingDestination = true }
          ComposerTextSection(
            model: model, mentions: mentions, selection: $selection, isComposing: $isComposing,
            replacement: $editorReplacement,
            placeholder: Self.placeholder(for: model.target),
            height: min(
              viewport.height,
              max(ReadingStyle.minimumTap, max(bodyLine + 16, min(240, viewport.height - 32)))),
            viewportSpace: composerViewportSpace,
            showsInlineSuggestions: showsInlineSuggestions,
            tracksCaret: tracksCaret,
            caretTrackingToken: caretTrackingToken,
            focusesAfterPresentation: zoomsFromButton,
            focusChanged: { editorFocused = $0 },
            caretRectChanged: { rect in
              if caret.updateCaretRect(rect, token: caretTrackingToken) { caretRevision &+= 1 }
            },
            editorFrameChanged: { frame in
              if caret.updateEditorFrame(frame) { caretRevision &+= 1 }
            },
            selectSuggestion: { selectSuggestion($0) },
            importImages: { importPastedOrDroppedImages($0) }
          )
          .padding(.leading, replyBodyIndent)
          if isQuoting {
            ComposerQuotePreview(
              context: model.context, owner: model.owner, images: images,
              environment: mediaEnvironment)
          }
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
          Group {
            ComposerAttachmentStrip(
              model: model, open: { attachmentDetail = $0 }, retryUpload: { requestPost() }
            ) {
              mediaControls
            }
            ComposerImportFeedback(model: model) {
              importingTask?.cancel()
              importingTask = nil
              model.cancelAttachmentImport()
            }
          }
          .padding(.leading, replyBodyIndent)
          .disabled(
            model.postState == .posting || model.mediaIntentLocked || model.checkingPublication
          )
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
      }
      .padding(.vertical, ReadingStyle.rowTop).readingColumn()
      // The strip comes with the first attachment and goes with the last, so what drives its
      // arrival, and the tap for each attachment added or removed, stays out here.
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: model.attachments.isEmpty)
      .readingHaptic(.press, trigger: model.attachments.count)
    }

    var editorContent: some View {
      VStack(spacing: 0) {
        // A reply's header scrolls under the post it answers; others stay over the text. Short
        // of height it moves into the navigation bar while the text is edited: it fades out
        // and the text rises in its place, instead of jumping up.
        if !compactAccountIdentity && !isReplying {
          accountHeader
            .padding(.top, ReadingStyle.rowTop).padding(.bottom, ReadingStyle.rowBottom)
            .readingColumn()
            // Text scrolled under the header stops at a hairline instead of a hard cut.
            .overlay(alignment: .bottom) { ComposerHeaderDivider(scrollEdge: scrollEdge) }
            .transition(.opacity)
        }
        ScrollViewReader { proxy in
          GeometryReader { geometry in
            let suggestionsEnabled =
              !mentions.candidates.isEmpty && !model.sendDelay.locksEditing
              && model.postState != .posting && !model.mediaIntentLocked
              && !model.checkingPublication
            let tracksCaret =
              suggestionsEnabled && !dynamicType.isAccessibilitySize
              && geometry.size.width
                >= ComposerSuggestionLayout.minimumWidth
                + ComposerSuggestionLayout.horizontalInset * 2
              && geometry.size.height > 0
            let caretToken = caret.setTracking(tracksCaret)
            let suggestionPlacement: ComposerSuggestionPlacement? = {
              guard suggestionsEnabled else { return nil }
              guard tracksCaret else { return .inlineFallback }
              // Read the revision only while anchored suggestions track the caret.
              _ = caretRevision
              guard case .resolved(let rect) = caret.measurement else { return nil }
              let frame = caret.editorFrameInViewport
              let caretInViewport = rect.flatMap {
                frame.height > 0 ? $0.offsetBy(dx: frame.minX, dy: frame.minY) : nil
              }
              return ComposerSuggestionLayout.resolve(
                viewportSize: geometry.size,
                caretRectInViewport: caretInViewport,
                candidateCount: mentions.candidates.count,
                isAccessibilitySize: dynamicType.isAccessibilitySize)
            }()
            ScrollView {
              composerSections(
                viewport: geometry.size,
                showsInlineSuggestions: suggestionPlacement == .inlineFallback,
                tracksCaret: tracksCaret,
                caretTrackingToken: caretToken)
            }
            .coordinateSpace(name: composerViewportSpace)
            .accessibilityIdentifier("composer-scroll")
            // The keyboard follows the finger down, as in the thread and X draft editors.
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { _, phase in
              scrollEdge.userScrolling = phase == .interacting
            }
            .clipped()
            .onScrollGeometryChange(for: Bool.self) {
              $0.contentOffset.y + $0.contentInsets.top > 1
            } action: { _, scrolled in
              if scrollEdge.scrolledUnderHeader != scrolled {
                scrollEdge.scrolledUnderHeader = scrolled
              }
            }
            .overlay(alignment: .topLeading) {
              ComposerAnchoredSuggestions(placement: suggestionPlacement) {
                ComposerSuggestionsList(
                  candidates: mentions.candidates, floating: true,
                  select: { selectSuggestion($0) })
              }
            }
            .onChange(of: editorFocused) {
              if editorFocused {
                proxy.scrollTo("composer-body")
              }
            }
            .onChange(of: model.attachments.map(\.id)) { previous, current in
              if current.contains(where: { !previous.contains($0) }) {
                proxy.scrollTo("composer-body", anchor: .top)
              }
            }
            .onChange(of: focusedPollChoice) {
              if let focusedPollChoice { scrollToPollChoice(focusedPollChoice, proxy: proxy) }
            }
            .onChange(of: model.poll?.choices.map(\.id)) { previous, current in
              handlePollChoiceIDsChanged(previous: previous, current: current, proxy: proxy)
            }
            // The visible height, under the status bar: a bar coming or going moves the
            // text as a keyboard does, and what is being edited is brought back into view.
            .onChange(
              of: CGSize(
                width: geometry.size.width,
                height: geometry.size.height - geometry.safeAreaInsets.top)
            ) {
              // A keyboard the finger is dragging down changes the height on every frame; the
              // text stays where the finger puts it.
              guard !scrollEdge.userScrolling else { return }
              if let focusedPollChoice {
                proxy.scrollTo(
                  ComposerPollSection.choiceScrollAnchor(focusedPollChoice), anchor: .top)
              } else if editorFocused {
                proxy.scrollTo("composer-body")
              }
            }
            .onChange(of: dynamicType) {
              if editorFocused { proxy.scrollTo("composer-body") }
            }
            .onChange(of: model.poll != nil) {
              guard model.poll != nil else { return }
              withAnimation(ReadingStyle.scroll(reduced: reduceMotion)) {
                proxy.scrollTo("composer-body", anchor: .top)
              }
            }
            .modifier(
              ComposerPollRequirementScroll(
                model: model, focusedChoice: focusedPollChoice, proxy: proxy))
          }
        }
        // Posting and what needs the writer sit in the page's status bar over the text, which
        // scrolls under it; the bar and the space it takes move in together.
        .pageStatusBars(edge: .top) {
          VStack(spacing: 0) {
            if showsFeedbackBar {
              ComposerFeedback { publicationFeedback }.transition(.opacity)
            }
          }
        }
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: showsFeedbackBar)
        ComposerBottomGlass(showsCountdown: model.sendDelay.showsFeedback) { morph in
          editorTools(morph: morph)
        } countdown: { morph in
          VStack(alignment: .leading, spacing: 6) {
            if !model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
              Text(model.text).lineLimit(2).font(.footnote)
                .accessibilityIdentifier("send-delay-body-preview")
            }
            SendDelayControls(controller: model.sendDelay)
          }
          .composerSendDelayBar(morph: morph)
        }
      }
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: compactAccountIdentity)
    }

    /// A sibling reserves its actual height before measuring the scrolling editor, including
    /// keyboard and Dynamic Type changes; scroll content insets are not a second height budget.
    func editorTools(morph: FloatingGlassMorph) -> some View {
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
      .composerToolCapsule(identifier: "composer-insert-tools", morph: morph)
      .reportComposerFrame("composer-insert-tools")
      .disabled(model.sendDelay.locksEditing)
    }

    var isQuoting: Bool {
      if case .quote = model.target { return true }
      return false
    }

    var isReplying: Bool {
      if case .reply = model.target { return true }
      return false
    }

    /// Every tool keeps its place: poll, GIF and “Continue as thread” are only disabled while
    /// they can't be used, so the tools never move as the post changes.
    var showsPollTool: Bool { !model.isThreadItem && model.target == .newPost }

    var compactTools: some View {
      HStack(spacing: ReadingStyle.columnSpacing) {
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
          Label("Add attachments", systemImage: "plus").composerTool()
        }
        .labelStyle(.iconOnly).accessibilityIdentifier("composer-add-menu")
        .accessibilityShowsLargeContentViewer()
        .reportComposerFrame("composer-add-menu")
        Spacer(minLength: 0)
        if showsCharacterCount { ComposerToolsRemainingCount(model: model) }
        draftMenu
      }
    }
    var regularTools: some View {
      HStack(spacing: ReadingStyle.columnSpacing) {
        attachmentControls
        if showsPollTool {
          Button {
            addPoll()
          } label: {
            Label("Add poll", systemImage: "chart.bar.xaxis").composerTool()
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
    /// The poll comes in where it goes and the text it follows comes to the top in the same
    /// motion (`onChange(of: model.poll != nil)`).
    func addPoll() {
      guard model.canAddPoll else { return }
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { model.addPoll() }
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

    var navigation: some View {
      NavigationStack {
        editorContent
          .background { ComposerPublicationPlanObserver(model: model) }
          .modifier(
            ComposerMentionSync(
              model: model, selection: $selection, isComposing: $isComposing,
              update: { updateMentions() })
          )
          .onChange(of: model.postState) { dismissConfirmedPost() }
          .modifier(ComposerHaptics(model: model))
          .onAppear { visible = true }
          .onDisappear {
            visible = false
            importingTask?.cancel()
            importingTask = nil
            model.cancelAttachmentImport()
            model.clearStalePublicationPlanCache()
            caret.setTracking(false)
            mentions.cancel()
          }
          .modifier(ActionConfirmationPresenter(confirmation: postConfirmation, owner: model.owner))
          .modifier(SendDelayLifecycle(controller: model.sendDelay, owner: model.owner))
          .navigationTitle(title)
          .savingStatus(model.saveState == .saving, saved: savedSubtitle)
          .modifier(ReadingPageBackground())
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            if compactAccountIdentity && !isReplying {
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
                ComposerPrimaryActionButton(
                  model: model, unsent: unsent, postTitle: postTitle,
                  requestPost: { requestPost() }, dismiss: { dismiss() })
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

  /// The suggestions floating under the caret: they come and go with a short grow and fade
  /// from the caret's line. Only showing them is animated; following the caret is not.
  private struct ComposerAnchoredSuggestions<Suggestions: View>: View {
    let placement: ComposerSuggestionPlacement?
    @ViewBuilder let list: () -> Suggestions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var frame: CGRect? {
      if case .anchored(let frame, _) = placement { return frame }
      return nil
    }
    var body: some View {
      ZStack(alignment: .topLeading) {
        if let frame {
          list()
            .frame(width: frame.width, height: frame.height, alignment: .topLeading)
            .transition(ReadingStyle.insertion(reduced: reduceMotion, anchor: .top))
            .offset(x: frame.minX, y: frame.minY)
            .zIndex(2)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: frame != nil)
    }
  }

  /// Holds the header-hairline scroll edge off `ComposerView`'s `@State`, so crossing the 1 pt
  /// threshold redraws only the hairline overlay instead of the whole editor.
  @MainActor @Observable final class ComposerScrollEdgeState {
    var scrolledUnderHeader = false
    /// A finger is moving the text (and with it, perhaps, the keyboard). Nothing draws it.
    @ObservationIgnored var userScrolling = false
  }

  /// The app's hairline under the account header, fading in once text scrolls under it.
  private struct ComposerHeaderDivider: View {
    let scrollEdge: ComposerScrollEdgeState
    @Environment(\.displayScale) private var displayScale
    var body: some View {
      Rectangle().fill(.separator.opacity(ReadingStyle.hairlineOpacity))
        .frame(height: 1 / max(1, displayScale))
        .opacity(scrollEdge.scrolledUnderHeader ? 1 : 0)
        .animation(ReadingStyle.fade, value: scrollEdge.scrolledUnderHeader)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
