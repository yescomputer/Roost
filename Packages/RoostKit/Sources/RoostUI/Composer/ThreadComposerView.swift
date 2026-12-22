#if canImport(UIKit)
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostText
  import SwiftUI
  import UIKit

  struct ThreadComposerPresentation: Identifiable {
    let id = UUID()
    let model: ThreadComposerModel
  }

  /// The thread editor asks for the keyboard in one part at a time; a part not yet on screen
  /// takes it when it arrives.
  struct ThreadPartFocusRequest {
    private(set) var id: UUID?
    private(set) var token: UInt64 = 0
    mutating func request(_ id: UUID) {
      self.id = id
      token &+= 1
    }
    mutating func fulfilled(_ id: UUID) { if self.id == id { self.id = nil } }
    func token(for id: UUID) -> UInt64 { self.id == id ? token : 0 }
  }

  /// A thread as one conversation in the post editor's container: each part with the account's
  /// avatar, joined by the timeline's line, ending in "Add to thread…". The bottom tools hold
  /// the current part's attachments and details, its count and the thread's other actions.
  struct ThreadComposerView: View {
    @Environment(\.readingServices.preferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.readingDisplay) private var display
    @State private var postConfirmation: ActionConfirmation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.readingAccount.composerAccount) private var account
    let model: ThreadComposerModel
    var onConfirmed: (PostIdentity) -> Void = { _ in }
    /// Called after the close prompt saved the thread, so the tab can confirm it once the editor
    /// is gone.
    var onDraftSaved: () -> Void = {}
    init(
      model: ThreadComposerModel,
      onConfirmed: @escaping (PostIdentity) -> Void = { _ in },
      onDraftSaved: @escaping () -> Void = {}
    ) {
      self.model = model
      self.onConfirmed = onConfirmed
      self.onDraftSaved = onDraftSaved
      _postConfirmation = State(initialValue: ActionConfirmation(owner: model.owner))
    }
    @State private var editing: ComposerPresentation?
    @State private var confirmingClose = false
    @State private var pendingPostedPartURL: URL?
    @State private var confirmingStopSend = false
    @State private var confirmingDelete = false
    @State private var confirmingNotSent = false
    @State private var recoveryLink = ""
    @State private var removalGroup: ThreadDraft?
    @State private var removalIDs: [UUID] = []
    @State private var confirmingPartRemoval = false
    @State private var addingPart = false
    @State private var addPartGeneration: UInt64 = 0
    @State private var pendingAddedPartID: UUID?
    /// The part whose editor has the keyboard, as its editor reports it.
    @State private var focusedPart: UUID?
    @State private var focusRequest = ThreadPartFocusRequest()
    @State private var sheetReturnFocusPartID: UUID?
    @State private var listViewport = ThreadComposerListViewport.zero
    @State private var geometryStore = ThreadComposerGeometryStore()
    @State private var scrollTask: Task<Void, Never>?
    /// The part a scroll waiting for the keyboard will bring into view.
    @State private var settlingPart: UUID?
    @Namespace private var threadListSpace

    var body: some View {
      NavigationStack {
        ScrollViewReader { proxy in
          VStack(spacing: 0) {
            ScrollView {
              content(proxy: proxy)
                .padding(.vertical, ReadingStyle.rowTop).readingColumn()
            }
            .coordinateSpace(name: threadListSpace)
            .onGeometryChange(for: ThreadComposerListViewport.self) { proxy in
              ThreadComposerListViewport(
                top: proxy.safeAreaInsets.top,
                bottom: max(
                  proxy.safeAreaInsets.top, proxy.size.height - proxy.safeAreaInsets.bottom)
              )
            } action: { viewport in
              listViewport = viewport
              geometryStore.visibleRange = viewport.visibleRange
            }
            .scrollDismissesKeyboard(.interactively)
            .savingStatus(model.busy)
            // A sibling reserves its actual height above the keyboard so parts never sit behind
            // the bottom tools.
            ComposerBottomGlass(showsCountdown: model.sendDelay.showsFeedback) { morph in
              tools(morph: morph)
            } countdown: { morph in
              SendDelayControls(controller: model.sendDelay).composerSendDelayBar(morph: morph)
            }
          }
          .navigationTitle("Thread")
          .modifier(ReadingPageBackground())
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              ModalCloseButton {
                requestClose()
              }.disabled(
                model.busy || model.sendDelay.phase == .saving
              ).accessibilityIdentifier("thread-close")
            }
            ToolbarItem(placement: .confirmationAction) {
              if case .uncertain? = model.publication?.phase {
                ModalConfirmButton("Check post") {
                  if let post = recoveryPost,
                    case .uncertain(let attempt) = model.publication?.phase
                  {
                    Task { await model.recover(post, attempt: attempt) }
                  }
                }
                .disabled(recoveryPost == nil || model.busy)
                .accessibilityIdentifier("thread-recover")
              } else if !model.group.isComplete {
                ThreadPublishToolbarButton(model: model, title: publishTitle) {
                  let group = model.group
                  let edits = model.textEdits
                  let identity = account?.username.map { "@" + $0 } ?? account?.name ?? ""
                  let count = group.items.count - group.confirmed.count
                  postConfirmation.request(
                    owner: model.owner,
                    title: String(localized: group.confirmed.isEmpty ? "Publish all" : "Continue"),
                    message: identity + "\n"
                      + String(localized: "Unsent thread parts: \(count)"),
                    required: preferences?.confirmPost == true
                      && ((preferences?.postSendDelay ?? .off) == .off || !model.allowsSendDelay)
                  ) {
                    guard model.canPublish, model.group == group, model.textEdits == edits else {
                      return
                    }
                    model.requestStart(after: preferences?.postSendDelay ?? .off)
                  }
                }
              }
            }
          }
          .modifier(ActionConfirmationPresenter(confirmation: postConfirmation, owner: model.owner))
          .modifier(SendDelayLifecycle(controller: model.sendDelay, owner: model.owner))
          .modifier(ThreadDismissLock(model: model))
          .modifier(
            SendDelayCloseConfirmation(
              isPresented: $confirmingStopSend, controller: model.sendDelay,
              message: "This thread stays in your drafts."
            ) {
              onDraftSaved()
              openPendingPostedPartIfNeeded()
              dismiss()
            }
          )
          .sheet(
            item: $editing,
            onDismiss: {
              restorePartAfterDetailSheet(proxy: proxy)
            }
          ) { ComposerView(model: $0.model) }
          .alert("Save this thread?", isPresented: $confirmingClose) {
            Button("Save draft") {
              Task {
                if await model.finishEditing() {
                  onDraftSaved()
                  openPendingPostedPartIfNeeded()
                  dismiss()
                }
              }
            }
            Button(
              model.discardsWholeThreadOnClose ? "Discard thread" : "Discard changes",
              role: .destructive
            ) {
              Task {
                if await model.discardOnClose() {
                  openPendingPostedPartIfNeeded()
                  dismiss()
                }
              }
            }
            .accessibilityIdentifier("thread-discard")
            Button("Keep editing", role: .cancel) { pendingPostedPartURL = nil }
          }
          .alert(
            "Delete this part?", isPresented: $confirmingPartRemoval
          ) {
            Button("Delete part", role: .destructive) {
              guard model.group == removalGroup else { return }
              let offsets = IndexSet(
                model.group.items.indices.filter {
                  removalIDs.contains(model.group.items[$0].id)
                })
              Task { await model.remove(offsets) }
            }
            Button("Cancel", role: .cancel) { removalIDs = [] }
          } message: {
            Text("Only this unsent part is deleted. Posts already sent to X remain.")
          }
          .alert(
            "Delete the local thread draft?", isPresented: $confirmingDelete
          ) {
            Button("Delete local thread draft", role: .destructive) {
              Task { await model.deleteLocalDraft() }
            }
            Button("Cancel", role: .cancel) {}
          } message: {
            Text("Posts already sent to X will remain.")
          }
          .alert(
            "Confirm this part was not sent?", isPresented: $confirmingNotSent
          ) {
            Button("I checked: not sent") {
              if case .uncertain(let attempt) = model.publication?.phase {
                Task { await model.acknowledgeNotSent(attempt: attempt) }
              }
            }
            Button("Cancel", role: .cancel) {}
          } message: {
            Text(
              "Check your profile and replies first. If the post exists, use its link to confirm it. A mistaken confirmation can create a duplicate."
            )
          }
          .task { await model.observe() }
          .task { await focusContinuation() }
          .onDisappear {
            scrollTask?.cancel()
            scrollTask = nil
            model.invalidate()
            if editing == nil { Task { await model.discardEmptyDraft() } }
          }
          .onChange(of: focusedPart) { _, partID in
            if let partID {
              let includeFooter = pendingAddedPartID == partID
              if !includeFooter { pendingAddedPartID = nil }
              scheduleScrollToPart(
                partID, proxy: proxy, settleAfterKeyboard: true, includeFooter: includeFooter)
            }
          }
          .onChange(of: listViewport) {
            if let partID = focusedPart {
              if pendingAddedPartID == partID {
                scheduleScrollToPart(
                  partID, proxy: proxy, settleAfterKeyboard: false, includeFooter: true)
              } else if settlingPart != partID {
                scrollPartIfNeeded(partID, proxy: proxy, animated: false)
              }
            }
          }
          .onChange(of: model.group.items.map(\.attachments.count)) {
            if let partID = focusedPart {
              scheduleScrollToPart(partID, proxy: proxy, settleAfterKeyboard: false)
            }
          }
          .onChange(of: model.lastAddedPartID) { _, addedID in
            guard let addedID else { return }
            Task { await revealAddedPart(addedID, proxy: proxy) }
          }
          .onChange(of: model.group.isComplete) {
            if model.group.isComplete, let first = model.group.confirmed.first {
              onConfirmed(first.post)
              dismiss()
            }
          }
          .onChange(of: model.deleted) { if model.deleted { dismiss() } }
        }
      }
      .accessibilityIdentifier("thread-editor")
    }

    /// Where the thread stands, its parts, "Add to thread…" and what still blocks publishing.
    private func content(proxy: ScrollViewProxy) -> some View {
      let layout = ReadingLayout(display.density)
      let confirmedCount = model.group.confirmed.count
      return VStack(alignment: .leading, spacing: 0) {
        if model.isRunning || !model.group.confirmed.isEmpty || !recoversCurrentPart {
          VStack(alignment: .leading, spacing: layout.componentSpacing) {
            if model.isRunning || !model.group.confirmed.isEmpty {
              Text("\(confirmedCount) of \(model.group.items.count) posted")
                .font(.footnote).foregroundStyle(.secondary)
                .rollingCount(confirmedCount)
                .accessibilityIdentifier("thread-progress")
            }
            if !recoversCurrentPart { status }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.bottom, layout.moduleSpacing)
        }
        Group {
          ForEach(model.group.items.enumerated(), id: \.element.id) { index, item in
            let editable = index >= confirmedCount && model.canEdit
            ThreadComposerPartRow(
              model: model, item: item, index: index,
              confirmed: index < confirmedCount ? model.group.confirmed[index] : nil,
              partStatus: partStatus(index: index),
              canEdit: model.canEdit,
              keepFieldEnabled: addingPart,
              closeDisabled: model.busy || model.sendDelay.phase == .saving,
              showsRecoveryStatus: recoversCurrentPart && index == confirmedCount,
              focusRequest: focusRequest.token(for: item.id),
              canMoveUp: editable && index > confirmedCount,
              canMoveDown: editable && index < model.group.items.count - 1,
              listSpace: threadListSpace,
              geometryStore: geometryStore,
              focusChanged: { focused in
                if focused {
                  focusRequest.fulfilled(item.id)
                  focusedPart = item.id
                } else if focusedPart == item.id {
                  focusedPart = nil
                }
              },
              onFocusedEditorHeightChanged: { partID in
                scrollPartIfNeeded(partID, proxy: proxy, animated: false)
              },
              onOpenPostedPart: { requestClose(opening: $0) },
              onEditDetails: { openDetails(item.id) },
              onMove: { up in
                Task {
                  await model.move(IndexSet(integer: index), to: up ? index - 1 : index + 2)
                }
              },
              onRemove: { requestRemoval(IndexSet(integer: index)) },
              recoveryStatus: { status }
            )
            .id(item.id)
          }
          addPartRow
          ThreadPartsFooter(
            model: model, itemCount: model.group.items.count,
            listSpace: threadListSpace, geometryStore: geometryStore
          )
          .padding(.leading, ReadingStyle.avatar + layout.columnSpacing)
        }
        .disabled(model.sendDelay.locksEditing)
        if model.failed { failure.padding(.top, layout.moduleSpacing) }
      }
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: model.group.items.map(\.id))
    }

    private var addPartRow: some View {
      ComposerAddToThreadRow(owner: model.owner) { Task { await addPart() } }
        .disabled(!model.canAdd)
        .id(ThreadComposerScrollPolicy.addPartRowID)
        .accessibilityIdentifier("thread-add-part")
    }

    private var failure: some View {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        if model.conflict {
          StatusRow(
            tone: .failure,
            Text(
              "This thread changed in another window. Reload its saved state before continuing."
            ))
        } else {
          StatusRow(
            tone: .failure,
            Text("This step could not be completed. Saved drafts and confirmed posts are kept."))
        }
        Button("Reload saved thread") { Task { await model.reload() } }
          .font(.footnote).buttonStyle(.borderless)
          .disabled(model.busy || model.isRunning)
          .accessibilityIdentifier("thread-reload")
      }
    }

    /// The part being written: the one with the keyboard, else the last one not yet posted.
    private var activePartID: UUID? {
      let unsent = model.group.items.dropFirst(model.group.confirmed.count)
      if let focusedPart, unsent.contains(where: { $0.id == focusedPart }) { return focusedPart }
      return unsent.last?.id
    }

    /// The current part's attachments and details, its count, and the thread's other actions,
    /// as the post editor keeps its tools, count and Drafts. Ordering is in each part's menu.
    private func tools(morph: FloatingGlassMorph) -> some View {
      HStack(spacing: ReadingStyle.columnSpacing) {
        Button {
          if let activePartID { openDetails(activePartID) }
        } label: {
          Label("Attachments and details", systemImage: "photo.on.rectangle")
            .labelStyle(.iconOnly).composerTool()
        }
        .disabled(activePartID == nil || !model.canEdit)
        .accessibilityShowsLargeContentViewer()
        .accessibilityIdentifier("thread-part-details")
        Spacer(minLength: 0)
        if let activePartID {
          // Another part's count is another count: it fades in instead of rolling the number
          // from the last part's.
          ThreadPartRemainingCount(model: model, itemID: activePartID)
            .reportComposerFrame("thread-remaining")
            .id(activePartID)
            .transition(.opacity)
        }
        // A thread with nothing saved (or an unconfirmed post continuation) is discarded on
        // close; there is nothing in Drafts to delete yet.
        if !model.savedIsEmpty && !model.hasUnsavedContinuation {
          ReadingMenu {
            Button("Delete local thread draft", systemImage: "trash", role: .destructive) {
              confirmingDelete = true
            }
            .disabled(!model.canEdit || model.sendDelay.locksEditing)
            .accessibilityIdentifier("thread-delete-local")
          } label: {
            Label("More", systemImage: "ellipsis").labelStyle(.iconOnly).composerTool()
          }
          .accessibilityShowsLargeContentViewer()
          .accessibilityIdentifier("thread-actions")
        }
      }
      .animation(ReadingStyle.fade, value: activePartID)
      .composerToolCapsule(identifier: "thread-tools", morph: morph)
      .reportComposerFrame("thread-tools")
      .disabled(model.sendDelay.locksEditing)
    }

    private func openDetails(_ id: UUID) {
      let previousFocus = focusedPart
      Task {
        if await model.saveTextChanges(), let editor = model.editor(for: id) {
          sheetReturnFocusPartID = previousFocus
          editing = ComposerPresentation(model: editor)
        }
      }
    }

    /// An empty part goes at once; only parts with content ask first.
    private func requestRemoval(_ offsets: IndexSet) {
      let empty = offsets.allSatisfy { index in
        guard model.group.items.indices.contains(index) else { return false }
        let item = model.group.items[index]
        return model.text(for: item.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && item.allAttachments.isEmpty && item.poll == nil
      }
      if empty {
        Task { await model.remove(offsets) }
        return
      }
      removalGroup = model.group
      removalIDs = offsets.compactMap {
        model.group.items.indices.contains($0) ? model.group.items[$0].id : nil
      }
      confirmingPartRemoval = !removalIDs.isEmpty
    }

    private func addPart() async {
      guard !addingPart, model.canAdd else { return }
      addingPart = true
      await model.add()
      addingPart = false
    }

    /// A post continued as a thread opens with the keyboard in its new, empty part. Its parts
    /// can be edited only once the thread is saved, and its editor reaches the window with the
    /// sheet, so the request repeats until it is answered.
    private func focusContinuation() async {
      guard model.hasUnsavedContinuation,
        let part = model.group.items.first(where: {
          $0.allAttachments.isEmpty && model.text(for: $0.id).isEmpty
        })
      else { return }
      for _ in 0..<50 {
        guard !Task.isCancelled, focusedPart == nil, editing == nil else { return }
        if model.canEdit { focusRequest.request(part.id) }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }

    /// A part just added (from "Add to thread…" or elsewhere) comes into view with the keyboard
    /// in it, and the footer under it stays above the tools.
    private func revealAddedPart(_ addedID: UUID, proxy: ScrollViewProxy) async {
      addPartGeneration &+= 1
      let generation = addPartGeneration
      let previousFocus = focusedPart
      pendingAddedPartID = addedID
      await Task.yield()
      guard addPartGeneration == generation, !Task.isCancelled, editing == nil else { return }
      if let focusID = ThreadComposerScrollPolicy.postAddFocusID(
        addedID: addedID, canEdit: model.canEdit,
        locksEditing: model.sendDelay.locksEditing, itemIDs: model.group.items.map(\.id),
        confirmedCount: model.group.confirmed.count
      ) {
        if focusedPart != focusID { focusRequest.request(focusID) }
        scheduleScrollToPart(
          focusID, proxy: proxy, settleAfterKeyboard: true, includeFooter: true,
          retryFocusFrom: previousFocus)
      } else if model.group.items.contains(where: { $0.id == addedID }) {
        scheduleScrollToPart(
          addedID, proxy: proxy, settleAfterKeyboard: false, requiresFocus: false,
          includeFooter: true)
      }
    }

    private func scrollPartIfNeeded(
      _ partID: UUID, proxy: ScrollViewProxy, animated: Bool
    ) {
      guard
        let anchor = ThreadComposerScrollPolicy.anchor(
          editorSpan: geometryStore.editorSpans[partID],
          rowSpan: geometryStore.rowSpans[partID],
          visibleRange: geometryStore.visibleRange
        )
      else { return }
      let unitPoint: UnitPoint =
        switch anchor {
        case .top: .top
        case .center: .center
        case .bottom: .bottom
        }
      performScroll(proxy: proxy, id: partID, anchor: unitPoint, animated: animated)
    }

    private func performScroll<ID: Hashable>(
      proxy: ScrollViewProxy, id: ID, anchor: UnitPoint, animated: Bool
    ) {
      withAnimation(animated ? ReadingStyle.scroll(reduced: reduceMotion) : nil) {
        proxy.scrollTo(id, anchor: anchor)
      }
    }

    private func shouldRevealFooter(for partID: UUID) -> Bool {
      guard model.emptyPart != nil else { return false }
      return ThreadComposerScrollPolicy.canRevealFooterWithEditor(
        editorSpan: geometryStore.editorSpans[partID],
        footerSpan: geometryStore.footerSpan,
        visibleRange: geometryStore.visibleRange
      )
    }

    /// Brings a part into view for one action of the writer's (adding it, moving the keyboard
    /// into it) with one visible scroll: an action that brings the keyboard waits for it and
    /// then moves once, and the corrections meanwhile (the keyboard changing the viewport,
    /// the part's attachments) leave that move to it instead of jumping first.
    private func scheduleScrollToPart(
      _ partID: UUID, proxy: ScrollViewProxy, settleAfterKeyboard: Bool,
      requiresFocus: Bool = true, includeFooter: Bool = false,
      retryFocusFrom: UUID? = nil
    ) {
      let matchesTarget: @MainActor () -> Bool = {
        guard !Task.isCancelled else { return false }
        return requiresFocus ? focusedPart == partID : pendingAddedPartID == partID
      }
      if !settleAfterKeyboard {
        guard settlingPart != partID else { return }
        scrollPartIfNeeded(partID, proxy: proxy, animated: false)
      }
      settlingPart = settleAfterKeyboard ? partID : nil
      scrollTask?.cancel()
      scrollTask = Task { @MainActor in
        defer { if settlingPart == partID, !Task.isCancelled { settlingPart = nil } }
        await Task.yield()
        if requiresFocus, focusedPart != partID,
          focusedPart == nil || focusedPart == retryFocusFrom,
          editing == nil, model.canEdit, !model.sendDelay.locksEditing,
          pendingAddedPartID == partID
        {
          // A part's editor may reach the window on the next frame after scrollTo.
          try? await Task.sleep(for: .milliseconds(30))
          guard !Task.isCancelled, pendingAddedPartID == partID, editing == nil,
            model.canEdit, !model.sendDelay.locksEditing,
            focusedPart == nil || focusedPart == retryFocusFrom
          else { return }
          focusRequest.request(partID)
        }
        guard matchesTarget() else { return }
        if settleAfterKeyboard {
          try? await Task.sleep(for: .milliseconds(250))
          guard matchesTarget() else { return }
          await settleScroll(partID, proxy: proxy, animated: true, includeFooter: includeFooter)
        } else {
          await settleScroll(partID, proxy: proxy, animated: false, includeFooter: includeFooter)
          guard includeFooter else { return }
          try? await Task.sleep(for: .milliseconds(100))
          guard matchesTarget() else { return }
          await settleScroll(partID, proxy: proxy, animated: false, includeFooter: includeFooter)
        }
      }
    }

    private func settleScroll(
      _ partID: UUID, proxy: ScrollViewProxy, animated: Bool, includeFooter: Bool
    ) async {
      guard includeFooter, shouldRevealFooter(for: partID) else {
        scrollPartIfNeeded(partID, proxy: proxy, animated: animated)
        return
      }
      // Scroll "Add to thread…" high enough to show the footer, then scroll the footer itself to
      // the bottom edge so it stays visible above the bottom tools and keyboard.
      let anchorY = ThreadComposerScrollPolicy.footerRevealAnchorY(
        footerSpan: geometryStore.footerSpan, visibleRange: geometryStore.visibleRange)
      performScroll(
        proxy: proxy, id: ThreadComposerScrollPolicy.addPartRowID,
        anchor: UnitPoint(x: 0.5, y: anchorY), animated: animated)
      // The corrections below are not animated; they wait for the move to finish instead of
      // cutting it short, and are no-ops when it already landed in place.
      if animated { try? await Task.sleep(for: .milliseconds(300)) } else { await Task.yield() }
      guard !Task.isCancelled else { return }
      if shouldRevealFooter(for: partID),
        ThreadComposerScrollPolicy.needsFooterReveal(
          footerSpan: geometryStore.footerSpan, visibleRange: geometryStore.visibleRange)
      {
        performScroll(
          proxy: proxy, id: ThreadComposerScrollPolicy.emptyPartFooterID,
          anchor: .bottom, animated: false)
        await Task.yield()
      }
      if !Task.isCancelled {
        scrollPartIfNeeded(partID, proxy: proxy, animated: false)
      }
    }

    private func restorePartAfterDetailSheet(proxy: ScrollViewProxy) {
      let previous = sheetReturnFocusPartID
      sheetReturnFocusPartID = nil
      guard
        let targetID = ThreadComposerScrollPolicy.resumedPartID(
          previousFocusedID: previous,
          itemIDs: model.group.items.map(\.id),
          confirmedCount: model.group.confirmed.count,
          canEdit: model.canEdit
        )
      else { return }
      scrollTask?.cancel()
      scrollTask = Task { @MainActor in
        // Bring the part into view first in case attachments above pushed it off-screen, then
        // restore focus once the sheet presentation finishes tearing down.
        scrollPartIfNeeded(targetID, proxy: proxy, animated: false)
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled, editing == nil,
          ThreadComposerScrollPolicy.resumedPartID(
            previousFocusedID: targetID,
            itemIDs: model.group.items.map(\.id),
            confirmedCount: model.group.confirmed.count,
            canEdit: model.canEdit
          ) == targetID
        else { return }
        // The keyboard comes back first; the part then moves once, above it.
        focusRequest.request(targetID)
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled, focusedPart == targetID else { return }
        scrollPartIfNeeded(targetID, proxy: proxy, animated: true)
      }
    }

    private func requestClose(opening url: URL? = nil) {
      // Commit an active text field's marked text before classifying an empty group.
      UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      // Closing during the hold before sending would silently stop the thread.
      if model.sendDelay.isWaiting || model.sendDelay.phase == .paused {
        pendingPostedPartURL = url
        confirmingStopSend = true
      } else if !model.needsCloseConfirmation {
        // Unsaved text or a newly continued post asks first, as the post editor does.
        Task {
          if await model.finishEditing() {
            if let url { openURL(url) }
            dismiss()
          }
        }
      } else {
        pendingPostedPartURL = url
        confirmingClose = true
      }
    }

    private func openPendingPostedPartIfNeeded() {
      guard let url = pendingPostedPartURL else { return }
      pendingPostedPartURL = nil
      openURL(url)
    }

    private var recoversCurrentPart: Bool {
      guard model.group.confirmed.count < model.group.items.count else { return false }
      switch model.publication?.phase {
      case .failed?, .uncertain?, .needsVerification?: return true
      default: return false
      }
    }

    @ViewBuilder private var status: some View {
      ThreadOptionsBlockedNotice(model: model)
      if !model.publishingAvailable {
        StatusRow(tone: .unknown, Text("Posting is unavailable. You can keep editing this draft."))
      }
      switch model.publication?.phase {
      case .preparing?, .verifying?:
        if let publication = model.publication {
          ThreadPublicationSummary(snapshot: publication, stopIdentifier: "thread-stop") {
            Task { await model.stopAfterCurrent() }
          }
        }
      case .completed?:
        StatusRow(tone: .success, Text("Thread posted.")).accessibilityIdentifier(
          "thread-completed")
      case .stopped?:
        StatusRow(
          tone: .unknown,
          Text("Thread stopped. Confirmed posts are kept; unsent parts remain drafts."))
      case .failed(.publishing)? where model.publication?.failureCause == .rateLimited:
        PostingLimitNotice()
      case .failed?:
        StatusRow(
          tone: .failure,
          Text("The next part could not be prepared. Edit it and continue from the saved prefix."))
      case .needsVerification?:
        StatusRow(
          tone: .unknown,
          Text("This post was acknowledged. A fresh detail check is required before continuing.")
        )
        .accessibilityIdentifier("thread-needs-verification")
      case .uncertain?:
        if model.publication?.failureCause == .rateLimited { PostingLimitNotice() }
        StatusRow(
          tone: .unknown,
          Text(
            "The next part may already be on X. Later parts have not been sent. Confirm this part before continuing."
          )
        )
        .accessibilityIdentifier("thread-uncertain")
        TextField("Link to the sent post", text: $recoveryLink)
          .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
          .composerField()
          .accessibilityIdentifier("thread-recovery-link")
        Button("I checked my profile and replies") { confirmingNotSent = true }
          .font(.footnote).buttonStyle(.borderless)
          .disabled(model.busy).accessibilityIdentifier("thread-not-sent-review")
      default: EmptyView()
      }
    }
    private var publishTitle: LocalizedStringKey {
      if case .needsVerification? = model.publication?.phase { return "Continue" }
      return model.group.confirmed.isEmpty ? "Publish all" : "Continue"
    }
    private func partStatus(index: Int) -> LocalizedStringKey? {
      guard index == model.group.confirmed.count else { return nil }
      switch model.publication?.phase {
      case .uncertain?: return "Delivery unknown"
      case .needsVerification?: return "Awaiting confirmation"
      default: return nil
      }
    }
    private var recoveryPost: PostIdentity? {
      guard let url = URL(string: recoveryLink.trimmingCharacters(in: .whitespacesAndNewlines)),
        url.scheme == "https", case .route(.post(let post, _)) = LinkResolver.resolve(url)
      else { return nil }
      return post
    }
  }
#endif
