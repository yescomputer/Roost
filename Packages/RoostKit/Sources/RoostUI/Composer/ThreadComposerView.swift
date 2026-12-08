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
    @State private var editMode = EditMode.inactive

    var body: some View {
      NavigationStack {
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
            // EnumeratedSequence's collection conformance requires iOS 26; keep the iOS 18
            // editor on an Array, keyed by each stable item identity.
            ForEach(Array(model.group.items.enumerated()), id: \.element.id) { index, item in
              part(item, index: index)
                .moveDisabled(index < model.group.confirmed.count || !model.canEdit)
                .deleteDisabled(index < model.group.confirmed.count || !model.canEdit)
            }
            .onMove { offsets, destination in Task { await model.move(offsets, to: destination) } }
            .onDelete { offsets in
              // An empty part goes at once; only parts with content ask first.
              let empty = offsets.allSatisfy { index in
                guard model.group.items.indices.contains(index) else { return false }
                let item = model.group.items[index]
                return model.text(for: item.id).trimmingCharacters(in: .whitespacesAndNewlines)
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
            Button("Add part", systemImage: "plus") { Task { await model.add() } }
              .foregroundStyle(
                model.canAdd && !model.sendDelay.locksEditing ? readingAccent : Color.secondary
              )
              .disabled(!model.canAdd).accessibilityIdentifier("thread-add-part")
          } header: {
            Text("Thread parts")
          } footer: {
            if model.group.items.count < 2 {
              Text("Add at least two parts to publish.")
            } else if let index = model.emptyPart {
              Text("Part \(index + 1) is empty. Write it or remove it to publish.")
                .accessibilityIdentifier("thread-empty-part")
            }
          }.disabled(model.sendDelay.locksEditing)
          if model.failed {
            Section {
              if model.conflict {
                Text(
                  "This thread changed in another window. Reload its saved state before continuing."
                )
              } else {
                Text("This step could not be completed. Saved drafts and confirmed posts are kept.")
              }
              Button("Reload saved thread") { Task { await model.reload() } }
                .disabled(model.busy || model.isRunning).accessibilityIdentifier("thread-reload")
            }
          }
          // A thread with nothing saved is discarded on close; there is nothing to remove yet.
          if !model.savedIsEmpty {
            Section {
              Button("Remove local thread draft", role: .destructive) { confirmingDelete = true }
                .disabled(!model.canEdit || model.sendDelay.locksEditing).accessibilityIdentifier(
                  "thread-delete-local")
            }
          }
        }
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
                if let post = recoveryPost, case .uncertain(let attempt) = model.publication?.phase
                {
                  Task { await model.recover(post, attempt: attempt) }
                }
              }
              .disabled(recoveryPost == nil || model.busy)
              .buttonStyle(.borderedProminent).accessibilityIdentifier("thread-recover")
            } else if !model.group.isComplete && !editMode.isEditing {
              Button {
                let group = model.group
                let edits = model.textEdits
                let identity = account?.username.map { "@" + $0 } ?? account?.name ?? ""
                let count = group.items.count - group.confirmed.count
                postConfirmation.request(
                  owner: model.owner, title: String(localized: "Publish thread"),
                  message: identity + "\n" + String(localized: "Unsent thread parts: \(count)"),
                  required: preferences?.confirmPost == true
                    && ((preferences?.postSendDelay ?? .off) == .off || !model.allowsSendDelay)
                ) {
                  guard model.canPublish, model.group == group, model.textEdits == edits else {
                    return
                  }
                  model.requestStart(after: preferences?.postSendDelay ?? .off)
                }
              } label: {
                ComposerPrimaryActionLabel(title: publishTitle)
              }.disabled(!model.canPublish || model.sendDelay.locksEditing)
                .primaryConfirmation().accessibilityIdentifier("thread-post")
            }
          }
        }
        .environment(\.editMode, $editMode)
        .modifier(ActionConfirmationPresenter(confirmation: postConfirmation, owner: model.owner))
        .modifier(SendDelayLifecycle(controller: model.sendDelay, owner: model.owner))
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if model.sendDelay.showsFeedback {
            SendDelayControls(controller: model.sendDelay).composerSendDelayBar()
          } else {
            tools
          }
        }
        .interactiveDismissDisabled(
          !model.textEdits.isEmpty || model.busy || model.isRunning || model.sendDelay.locksEditing
        )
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
        .sheet(item: $editing) { ComposerView(model: $0.model) }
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
            model.savedIsEmpty ? "Discard thread" : "Discard changes", role: .destructive
          ) {
            model.discardTextChanges()
            Task {
              await model.discardEmptyDraft()
              openPendingPostedPartIfNeeded()
              dismiss()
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
          model.invalidate()
          if editing == nil { Task { await model.discardEmptyDraft() } }
        }
        .onChange(of: model.group.isComplete) {
          if model.group.isComplete, let first = model.group.confirmed.first {
            onConfirmed(first.post)
            dismiss()
          }
        }
        .onChange(of: model.deleted) { if model.deleted { dismiss() } }
      }
      .accessibilityIdentifier("thread-editor")
    }

    /// Reordering is a secondary action, so it sits in the bottom tools where the post editor
    /// keeps Drafts; the navigation bar keeps close, the centred title and Post. Each part shows
    /// its own count under its text.
    private var tools: some View {
      HStack {
        Spacer(minLength: 0)
        Button {
          withAnimation { editMode = editMode.isEditing ? .inactive : .active }
        } label: {
          Text(editMode.isEditing ? "Done" : "Edit").composerToolLabel()
        }
        .disabled(!model.canEdit || model.sendDelay.locksEditing)
        .accessibilityShowsLargeContentViewer()
        .accessibilityIdentifier("thread-reorder")
      }
      .composerToolCapsule(identifier: "thread-tools")
    }

    private func requestClose(opening url: URL? = nil) {
      // Commit an active text field's marked text before classifying an empty group.
      UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      // Closing during the hold before sending would silently stop the thread.
      if model.sendDelay.isWaiting || model.sendDelay.phase == .paused {
        pendingPostedPartURL = url
        confirmingStopSend = true
      } else if model.textEdits.isEmpty || model.isEmpty {
        // Unsaved text asks first, as the post editor does; nothing unsaved just closes.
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

    private func part(_ item: Draft, index: Int) -> some View {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        HStack {
          // Labelled like the post editor's own field titles, so the text stays the focus.
          Text("Part \(index + 1)").font(ReadingStyle.name).foregroundStyle(.secondary)
          Spacer()
          if index < model.group.confirmed.count {
            Label("Posted", systemImage: "checkmark.circle")
          } else if let status = partStatus(index: index) {
            Text(status).foregroundStyle(.secondary)
          }
        }.font(ReadingStyle.metadata)
        if index < model.group.confirmed.count {
          Text(item.text).readingLineSpacing(item.text, size: 17).textSelection(.enabled)
        } else {
          TextField(
            "What would you like to share?",
            text: Binding(
              get: { model.text(for: item.id) }, set: { model.setText($0, for: item.id) }),
            // The post editor's placeholder colour, not the field's fainter default.
            prompt: Text("What would you like to share?").foregroundStyle(Color.secondary),
            axis: .vertical
          )
          .font(.body)
          .lineLimit(3...12).disabled(!model.canEdit)
          .accessibilityIdentifier("thread-text-" + item.id.uuidString)
          HStack {
            Spacer()
            ComposerRemainingCount(
              remaining: PostLength.remaining(model.text(for: item.id)),
              identifier: "thread-remaining-" + item.id.uuidString)
          }
        }
        if recoversCurrentPart, index == model.group.confirmed.count { status }
        if !item.attachments.isEmpty {
          ScrollView(.horizontal) {
            HStack {
              ForEach(item.attachments) { attachment in
                ComposerAttachmentThumbnail(
                  attachment: attachment, file: model.url(for: attachment)
                )
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
              }
            }
          }.scrollIndicators(.hidden)
        }
        if index < model.group.confirmed.count {
          let confirmation = model.group.confirmed[index]
          if let url = CanonicalLink.post(confirmation.post, username: nil) {
            Button {
              requestClose(opening: url)
            } label: {
              Text("Open posted part").minimumTapTarget()
            }.disabled(model.busy || model.sendDelay.phase == .saving).buttonStyle(.borderless)
              .accessibilityIdentifier("thread-open-part-" + item.id.uuidString)
          }
        } else {
          Button {
            Task {
              if await model.saveTextChanges(), let editor = model.editor(for: item.id) {
                editing = ComposerPresentation(model: editor)
              }
            }
          } label: {
            Text("Attachments and details").minimumTapTarget()
          }.disabled(!model.canEdit).buttonStyle(.borderless)
            .accessibilityIdentifier("thread-edit-part-" + item.id.uuidString)
        }
      }
      .padding(.vertical, ReadingStyle.componentSpacing)
      .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("thread-part-" + item.id.uuidString)
    }

    @ViewBuilder private var status: some View {
      if model.busy { ProgressView("Saving…") }
      if let blocked = model.optionsBlockedPart {
        Text(
          "Part \(blocked.index + 1) has post options that only the first part can carry. Open that part and remove its post options before publishing."
        )
        .font(.footnote).foregroundStyle(.orange)
        .accessibilityIdentifier("thread-options-blocked")
      }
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
      case .failed?:
        Text("The next part could not be prepared. Edit it and continue from the saved prefix.")
      case .needsVerification?:
        Text("This post was acknowledged. A fresh detail check is required before continuing.")
          .accessibilityIdentifier("thread-needs-verification")
      case .uncertain?:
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
#endif
