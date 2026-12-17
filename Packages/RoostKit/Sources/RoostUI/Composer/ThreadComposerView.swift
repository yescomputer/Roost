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

  struct ThreadComposerView: View {
    @Environment(\.readingDisplay.accent) private var readingAccent
    @Environment(\.readingServices.preferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var postConfirmation: ActionConfirmation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.readingAccount.composerAccount) private var account
    let model: ThreadComposerModel
    var onConfirmed: (PostIdentity) -> Void = { _ in }
    /// Called after the close prompt saved the thread, so the tab can confirm it once the editor
    /// is gone.
    var onDraftSaved: () -> Void = {}
    private let externalEditMode: Binding<EditMode>?
    init(
      model: ThreadComposerModel,
      onConfirmed: @escaping (PostIdentity) -> Void = { _ in },
      onDraftSaved: @escaping () -> Void = {},
      editMode: Binding<EditMode>? = nil
    ) {
      self.model = model
      self.onConfirmed = onConfirmed
      self.onDraftSaved = onDraftSaved
      self.externalEditMode = editMode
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
    @State private var ownedEditMode = EditMode.inactive
    private var editMode: EditMode {
      get { externalEditMode?.wrappedValue ?? ownedEditMode }
      nonmutating set {
        if let externalEditMode {
          externalEditMode.wrappedValue = newValue
        } else {
          ownedEditMode = newValue
        }
      }
    }
    @State private var refreshingEditMode = false
    @State private var addingPart = false
    @State private var addPartGeneration: UInt64 = 0
    @State private var pendingAddedPartID: UUID?
    @FocusState private var focusedPart: UUID?
    @State private var sheetReturnFocusPartID: UUID?
    @State private var listViewport = ThreadComposerListViewport.zero
    @State private var geometryStore = ThreadComposerGeometryStore()
    @State private var scrollTask: Task<Void, Never>?
    @Namespace private var threadListSpace

    private var isEditingParts: Bool { editMode.isEditing || refreshingEditMode }

    var body: some View {
      NavigationStack {
        ScrollViewReader { proxy in
          VStack(spacing: 0) {
            List {
              Section {
                ComposerAccountHeader(account: account, owner: model.owner).listRow()
              }
              Section {
                if model.isRunning || !model.group.confirmed.isEmpty {
                  Text("\(model.group.confirmed.count) of \(model.group.items.count) posted")
                    .accessibilityIdentifier("thread-progress")
                }
                if !recoversCurrentPart { status }
              }
              Section {
                ForEach(model.group.items.enumerated(), id: \.element.id) { index, item in
                  ThreadComposerPartRow(
                    model: model, item: item, index: index,
                    confirmed: index < model.group.confirmed.count
                      ? model.group.confirmed[index] : nil,
                    partStatus: partStatus(index: index),
                    canEdit: model.canEdit,
                    isEditingParts: isEditingParts,
                    keepFieldEnabled: addingPart,
                    closeDisabled: model.busy || model.sendDelay.phase == .saving,
                    showsRecoveryStatus: recoversCurrentPart
                      && index == model.group.confirmed.count,
                    focusedPart: $focusedPart,
                    listSpace: threadListSpace,
                    geometryStore: geometryStore,
                    onFocusedEditorHeightChanged: { partID in
                      scrollPartIfNeeded(partID, proxy: proxy, animated: false)
                    },
                    onOpenPostedPart: { requestClose(opening: $0) },
                    onEditDetails: {
                      let previousFocus = focusedPart
                      Task {
                        if await model.saveTextChanges(), let editor = model.editor(for: item.id) {
                          sheetReturnFocusPartID = previousFocus
                          editing = ComposerPresentation(model: editor)
                        }
                      }
                    },
                    recoveryStatus: { status }
                  )
                  .moveDisabled(index < model.group.confirmed.count || !model.canEdit)
                  .deleteDisabled(index < model.group.confirmed.count || !model.canEdit)
                }
                .onMove { offsets, destination in
                  Task { await model.move(offsets, to: destination) }
                }
                .onDelete { offsets in
                  // An empty part goes at once; only parts with content ask first.
                  let empty = offsets.allSatisfy { index in
                    guard model.group.items.indices.contains(index) else { return false }
                    let item = model.group.items[index]
                    return model.text(for: item.id).trimmingCharacters(
                      in: .whitespacesAndNewlines
                    )
                    .isEmpty && item.allAttachments.isEmpty && item.poll == nil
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
                Button("Add part", systemImage: "plus") {
                  Task { await addPartPreservingEditControls(proxy: proxy) }
                }
                .foregroundStyle(
                  model.canAdd && !refreshingEditMode && !model.sendDelay.locksEditing
                    ? readingAccent : Color.secondary
                )
                .disabled(!model.canAdd || refreshingEditMode)
                .id(ThreadComposerScrollPolicy.addPartRowID)
                .accessibilityIdentifier("thread-add-part")
              } header: {
                Text("Thread parts")
              } footer: {
                ThreadPartsFooter(
                  model: model, itemCount: model.group.items.count,
                  listSpace: threadListSpace, geometryStore: geometryStore
                )
              }.disabled(model.sendDelay.locksEditing)
              if model.failed {
                Section {
                  if model.conflict {
                    Text(
                      "This thread changed in another window. Reload its saved state before continuing."
                    )
                  } else {
                    Text(
                      "This step could not be completed. Saved drafts and confirmed posts are kept."
                    )
                  }
                  Button("Reload saved thread") { Task { await model.reload() } }
                    .disabled(model.busy || model.isRunning).accessibilityIdentifier(
                      "thread-reload")
                }
              }
              // A thread with nothing saved (or an unconfirmed post continuation) is discarded
              // on close; there is nothing in Drafts to remove yet.
              if !model.savedIsEmpty && !model.hasUnsavedContinuation {
                Section {
                  Button("Remove local thread draft", role: .destructive) {
                    confirmingDelete = true
                  }
                  .disabled(!model.canEdit || model.sendDelay.locksEditing)
                  .accessibilityIdentifier("thread-delete-local")
                }
              }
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
            .environment(\.editMode, externalEditMode ?? $ownedEditMode)
            .scrollDismissesKeyboard(.interactively)
            // A sibling reserves its actual height above the keyboard so List cells never sit
            // behind the bottom tools.
            if model.sendDelay.showsFeedback {
              SendDelayControls(controller: model.sendDelay).composerSendDelayBar()
            } else {
              tools
            }
          }
          .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
          .navigationTitle("Thread")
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
                Button("Check post") {
                  if let post = recoveryPost,
                    case .uncertain(let attempt) = model.publication?.phase
                  {
                    Task { await model.recover(post, attempt: attempt) }
                  }
                }
                .disabled(recoveryPost == nil || model.busy)
                .buttonStyle(.borderedProminent).accessibilityIdentifier("thread-recover")
              } else if !model.group.isComplete && !isEditingParts {
                ThreadPublishToolbarButton(model: model, title: publishTitle) {
                  let group = model.group
                  let edits = model.textEdits
                  let identity = account?.username.map { "@" + $0 } ?? account?.name ?? ""
                  let count = group.items.count - group.confirmed.count
                  postConfirmation.request(
                    owner: model.owner, title: String(localized: "Publish thread"),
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
            "Remove these local thread parts?", isPresented: $confirmingPartRemoval
          ) {
            Button("Remove", role: .destructive) {
              guard model.group == removalGroup else { return }
              let offsets = IndexSet(
                model.group.items.indices.filter {
                  removalIDs.contains(model.group.items[$0].id)
                })
              Task { await model.remove(offsets) }
            }
            Button("Cancel", role: .cancel) { removalIDs = [] }
          } message: {
            Text("Only unsent local parts are removed. Posts already sent to X remain.")
          }
          .alert(
            "Remove the local thread draft?", isPresented: $confirmingDelete
          ) {
            Button("Remove local thread draft", role: .destructive) {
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
          .onDisappear {
            scrollTask?.cancel()
            scrollTask = nil
            model.invalidate()
            if editing == nil { Task { await model.discardEmptyDraft() } }
          }
          // Refreshing List accessories briefly toggles editMode without ending reordering.
          .onChange(of: isEditingParts) { _, reordering in
            if reordering {
              dismissFocusForEditMode()
            } else {
              pendingAddedPartID = nil
            }
          }
          .onChange(of: model.lastAddedPartID) { _, addedID in
            guard isEditingParts, let addedID else { return }
            Task { await revealAddedPartWhileReordering(addedID, proxy: proxy) }
          }
          .onChange(of: focusedPart) { _, partID in
            if let partID {
              if isEditingParts {
                focusedPart = nil
                return
              }
              let includeFooter = pendingAddedPartID == partID
              if !includeFooter { pendingAddedPartID = nil }
              scheduleScrollToPart(
                partID, proxy: proxy, settleAfterKeyboard: true, includeFooter: includeFooter)
            }
          }
          .onChange(of: listViewport) {
            if let partID = focusedPart, !isEditingParts {
              if pendingAddedPartID == partID {
                scheduleScrollToPart(
                  partID, proxy: proxy, settleAfterKeyboard: false, includeFooter: true)
              } else {
                scrollPartIfNeeded(partID, proxy: proxy, animated: false)
              }
            } else if isEditingParts, let addedID = pendingAddedPartID {
              scheduleScrollToPart(
                addedID, proxy: proxy, settleAfterKeyboard: false, requiresFocus: false,
                includeFooter: true)
            }
          }
          .onChange(of: model.group.items.map(\.attachments.count)) {
            if let partID = focusedPart {
              scheduleScrollToPart(partID, proxy: proxy, settleAfterKeyboard: false)
            }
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

    /// Reordering is a secondary action, so it sits in the bottom tools where the post editor
    /// keeps Drafts; the navigation bar keeps close, the centred title and Post. Each part shows
    /// its own count under its text.
    private var tools: some View {
      Button {
        withAnimation { editMode = isEditingParts ? .inactive : .active }
      } label: {
        HStack {
          Spacer(minLength: 0)
          Text(isEditingParts ? "Done" : "Edit").composerToolLabel()
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
      }
      .disabled(!model.canEdit || refreshingEditMode || model.sendDelay.locksEditing)
      .accessibilityShowsLargeContentViewer()
      .accessibilityIdentifier("thread-reorder")
      .reportComposerFrame("thread-reorder")
      .composerToolCapsule(identifier: "thread-tools")
      .reportComposerFrame("thread-tools")
    }

    private func dismissFocusForEditMode() {
      focusedPart = nil
      pendingAddedPartID = nil
      sheetReturnFocusPartID = nil
      scrollTask?.cancel()
      scrollTask = nil
      addPartGeneration &+= 1
    }

    private func revealAddedPartWhileReordering(_ id: UUID, proxy: ScrollViewProxy) async {
      guard editMode.isEditing, model.canEdit, model.group.items.last?.id == id else { return }
      pendingAddedPartID = id
      refreshingEditMode = true
      await ListEditModeRefresh.cycle(
        { editMode = $0 },
        shouldRestore: { model.canEdit && !model.sendDelay.locksEditing }
      )
      refreshingEditMode = false
      guard editMode.isEditing, pendingAddedPartID == id, !Task.isCancelled else { return }
      scheduleScrollToPart(
        id, proxy: proxy, settleAfterKeyboard: false, requiresFocus: false, includeFooter: true)
    }

    private func addPartPreservingEditControls(proxy: ScrollViewProxy) async {
      guard !addingPart, !refreshingEditMode, model.canAdd else { return }
      addPartGeneration &+= 1
      let generation = addPartGeneration
      let previousFocus = focusedPart
      addingPart = true
      let addedID = await model.add()
      addingPart = false
      guard !isEditingParts, addPartGeneration == generation, let addedID else { return }
      pendingAddedPartID = addedID
      scrollPartIfNeeded(addedID, proxy: proxy, animated: false)
      await Task.yield()
      guard addPartGeneration == generation, !Task.isCancelled, editing == nil else { return }
      if let focusID = ThreadComposerScrollPolicy.postAddFocusID(
        addedID: addedID, isEditingParts: isEditingParts, canEdit: model.canEdit,
        locksEditing: model.sendDelay.locksEditing, itemIDs: model.group.items.map(\.id),
        confirmedCount: model.group.confirmed.count
      ) {
        if focusedPart != focusID { focusedPart = focusID }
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
      if animated && !reduceMotion {
        withAnimation(.default) { proxy.scrollTo(id, anchor: anchor) }
      } else {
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

    private func scheduleScrollToPart(
      _ partID: UUID, proxy: ScrollViewProxy, settleAfterKeyboard: Bool,
      requiresFocus: Bool = true, includeFooter: Bool = false,
      retryFocusFrom: UUID? = nil
    ) {
      let matchesTarget: @MainActor () -> Bool = {
        guard !Task.isCancelled else { return false }
        return requiresFocus ? focusedPart == partID : pendingAddedPartID == partID
      }
      scrollPartIfNeeded(partID, proxy: proxy, animated: false)
      scrollTask?.cancel()
      scrollTask = Task { @MainActor in
        await Task.yield()
        if requiresFocus, focusedPart != partID,
          focusedPart == nil || focusedPart == retryFocusFrom,
          editing == nil, model.canEdit, !model.sendDelay.locksEditing, !isEditingParts,
          pendingAddedPartID == partID
        {
          // Off-screen List cells may finish mounting on the next frame after scrollTo.
          try? await Task.sleep(for: .milliseconds(30))
          guard !Task.isCancelled, pendingAddedPartID == partID, editing == nil,
            model.canEdit, !model.sendDelay.locksEditing, !isEditingParts,
            focusedPart == nil || focusedPart == retryFocusFrom
          else { return }
          focusedPart = partID
        }
        guard matchesTarget() else { return }
        await settleScroll(partID, proxy: proxy, animated: false, includeFooter: includeFooter)
        if settleAfterKeyboard || includeFooter {
          try? await Task.sleep(for: .milliseconds(settleAfterKeyboard ? 250 : 100))
          guard matchesTarget() else { return }
          await settleScroll(
            partID, proxy: proxy, animated: settleAfterKeyboard, includeFooter: includeFooter)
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
      // Scroll "Add part" high enough to mount the section footer, then scroll the footer itself
      // to the bottom edge so it stays visible above the bottom tools and keyboard.
      let anchorY = ThreadComposerScrollPolicy.footerRevealAnchorY(
        footerSpan: geometryStore.footerSpan, visibleRange: geometryStore.visibleRange)
      performScroll(
        proxy: proxy, id: ThreadComposerScrollPolicy.addPartRowID,
        anchor: UnitPoint(x: 0.5, y: anchorY), animated: animated)
      await Task.yield()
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
      // During reordering, cached row geometry can still predate insertion and undo this scroll.
      if !Task.isCancelled && !isEditingParts {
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
          canEdit: model.canEdit,
          isEditingParts: isEditingParts
        )
      else { return }
      scrollTask?.cancel()
      scrollTask = Task { @MainActor in
        // Bring the part into view first in case attachments above pushed it off-screen, then
        // restore focus once the sheet presentation finishes tearing down.
        scrollPartIfNeeded(targetID, proxy: proxy, animated: false)
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled, editing == nil, !isEditingParts,
          ThreadComposerScrollPolicy.resumedPartID(
            previousFocusedID: targetID,
            itemIDs: model.group.items.map(\.id),
            confirmedCount: model.group.confirmed.count,
            canEdit: model.canEdit,
            isEditingParts: isEditingParts
          ) == targetID
        else { return }
        focusedPart = targetID
        scrollPartIfNeeded(targetID, proxy: proxy, animated: false)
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
      if model.busy { ProgressView("Saving…") }
      ThreadOptionsBlockedNotice(model: model)
      if !model.publishingAvailable {
        Text("Posting is unavailable. You can keep editing this draft.")
      }
      switch model.publication?.phase {
      case .preparing?, .verifying?:
        if let publication = model.publication {
          ThreadPublicationSummary(snapshot: publication, stopIdentifier: "thread-stop") {
            Task { await model.stopAfterCurrent() }
          }
        }
      case .completed?: Text("Thread posted.").accessibilityIdentifier("thread-completed")
      case .stopped?: Text("Thread stopped. Confirmed posts are kept; unsent parts remain drafts.")
      case .failed(.publishing)? where model.publication?.failureCause == .rateLimited:
        PostingLimitNotice()
      case .failed?:
        Text("The next part could not be prepared. Edit it and continue from the saved prefix.")
      case .needsVerification?:
        Text("This post was acknowledged. A fresh detail check is required before continuing.")
          .accessibilityIdentifier("thread-needs-verification")
      case .uncertain?:
        if model.publication?.failureCause == .rateLimited { PostingLimitNotice() }
        Text(
          "The next part may already be on X. Later parts have not been sent. Confirm this part before continuing."
        )
        .accessibilityIdentifier("thread-uncertain")
        TextField("Link to the sent post", text: $recoveryLink)
          .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
          .accessibilityIdentifier("thread-recovery-link")
        Button("I checked my profile and replies") { confirmingNotSent = true }
          .disabled(model.busy).accessibilityIdentifier("thread-not-sent-review")
      default: EmptyView()
      }
    }
    private var publishTitle: LocalizedStringKey {
      if case .needsVerification? = model.publication?.phase { return "Continue" }
      return model.group.confirmed.isEmpty ? "Publish post" : "Continue"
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

  /// Renders a single thread part so typing in one part observes only that part's keyed text and
  /// remaining count rather than invalidating sibling parts or the enclosing list.
  private struct ThreadComposerPartRow<RecoveryStatus: View>: View {
    let model: ThreadComposerModel
    let item: Draft
    let index: Int
    let confirmed: ThreadPostConfirmation?
    let partStatus: LocalizedStringKey?
    let canEdit: Bool
    let isEditingParts: Bool
    let keepFieldEnabled: Bool
    let closeDisabled: Bool
    let showsRecoveryStatus: Bool
    let focusedPart: FocusState<UUID?>.Binding
    let listSpace: Namespace.ID
    let geometryStore: ThreadComposerGeometryStore
    let onFocusedEditorHeightChanged: (UUID) -> Void
    let onOpenPostedPart: (URL) -> Void
    let onEditDetails: () -> Void
    @ViewBuilder let recoveryStatus: () -> RecoveryStatus

    var body: some View {
      @Bindable var bindableModel = model
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
          HStack {
            // Labelled like the post editor's own field titles, so the text stays the focus.
            Text("Part \(index + 1)").font(ReadingStyle.name).foregroundStyle(.secondary)
            Spacer()
            if confirmed != nil {
              Label("Posted", systemImage: "checkmark.circle")
            } else if let partStatus {
              Text(partStatus).foregroundStyle(.secondary)
            }
          }.font(ReadingStyle.metadata)
          if confirmed != nil {
            Text(item.text).readingLineSpacing(item.text, size: 17).textSelection(.enabled)
          } else {
            TextField(
              "What would you like to share?",
              text: $bindableModel[partText: item.id],
              // The post editor's placeholder colour, not the field's fainter default.
              prompt: Text("What would you like to share?").foregroundStyle(Color.secondary),
              axis: .vertical
            )
            .font(.body)
            .lineLimit(3...12).disabled((!canEdit && !keepFieldEnabled) || isEditingParts)
            .allowsHitTesting(!isEditingParts)
            .background { if isEditingParts { ThreadPartFocusGuard() } }
            .focused(focusedPart, equals: item.id)
            .reportComposerFrame("thread-text-" + item.id.uuidString)
            .accessibilityIdentifier("thread-text-" + item.id.uuidString)
            HStack {
              Spacer()
              ThreadPartRemainingCount(model: model, itemID: item.id)
                .reportComposerFrame("thread-remaining-" + item.id.uuidString)
            }
          }
        }
        .onGeometryChange(for: ThreadComposerVerticalSpan.self) { proxy in
          let frame = proxy.frame(in: .named(listSpace))
          return ThreadComposerVerticalSpan(minY: frame.minY, maxY: frame.maxY)
        } action: { previous, current in
          geometryStore.editorSpans[item.id] = current
          if focusedPart.wrappedValue == item.id, abs(current.height - previous.height) > 0.5 {
            onFocusedEditorHeightChanged(item.id)
          }
        }
        if showsRecoveryStatus { recoveryStatus() }
        if !item.attachments.isEmpty {
          ScrollView(.horizontal) {
            HStack {
              ForEach(item.attachments) { attachment in
                ComposerAttachmentThumbnail(
                  attachment: attachment, owner: model.owner, attachments: model.attachments
                )
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
                .accessibilityIdentifier("thread-attachment-" + attachment.id.uuidString)
              }
            }
          }.scrollIndicators(.hidden)
        }
        if let confirmation = confirmed {
          if let url = CanonicalLink.post(confirmation.post, username: nil) {
            Button {
              onOpenPostedPart(url)
            } label: {
              Text("Open posted part").minimumTapTarget()
            }.disabled(closeDisabled).buttonStyle(.borderless)
              .accessibilityIdentifier("thread-open-part-" + item.id.uuidString)
          }
        } else {
          Button(action: onEditDetails) {
            Text("Attachments and details").minimumTapTarget()
          }.disabled(!canEdit).buttonStyle(.borderless)
            .accessibilityIdentifier("thread-edit-part-" + item.id.uuidString)
        }
      }
      .padding(.vertical, ReadingStyle.componentSpacing)
      .onGeometryChange(for: ThreadComposerVerticalSpan.self) { proxy in
        let frame = proxy.frame(in: .named(listSpace))
        return ThreadComposerVerticalSpan(minY: frame.minY, maxY: frame.maxY)
      } action: { span in
        geometryStore.rowSpans[item.id] = span
      }
      .onDisappear { geometryStore.clear(item.id) }
      .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("thread-part-" + item.id.uuidString)
    }
  }
#endif
