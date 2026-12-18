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

  extension ComposerView {
    func presentationLifecycle<Content: View>(_ content: Content) -> some View {
      content
        .modifier(ComposerDismissLock(model: model))
        .modifier(
          SendDelayCloseConfirmation(
            isPresented: $confirmingStopSend, controller: model.sendDelay,
            message: "This post stays in your drafts."
          ) {
            onDraftSaved?()
            dismiss()
          }
        )
        .task { await model.observePublication() }
        .task { await model.refreshCommunityIfNeeded() }
        .sheet(
          item: $draftPicker,
          onDismiss: {
            guard let choice = draftChoice else { return }
            draftChoice = nil
            onDraftSelected?(choice)
          }
        ) { picker in
          ComposerDraftPicker(model: picker) {
            draftChoice = picker.selected
            draftPicker = nil
          }
          // Short choices open half high, as the other light sheets do.
          .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $choosingDestination) {
          CommunityDestinationPicker(model: model).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingGifPicker) {
          if let gifImages {
            ComposerGifPicker(
              model: gifs, images: gifImages, environment: mediaEnvironment
            ) { candidate in
              guard let gif = DraftRemoteGif(candidate: candidate) else { return }
              _ = model.attachRemoteGif(gif)
              showingGifPicker = false
            }
          }
        }
        .sheet(item: $attachmentDetail) { request in
          ComposerAttachmentDetail(
            model: model, request: request, tagModel: tagModel, images: images,
            environment: mediaEnvironment)
        }
        // Present from the stable composer host, outside Form's recycled sections.
        .sheet(item: $choicePhotoPreview) { item in
          NavigationStack {
            ComposerChoicePhoto(url: item.url)
              .navigationTitle("Preview choice photo")
              .navigationBarTitleDisplayMode(.inline)
              .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                  ModalCloseButton { choicePhotoPreview = nil }
                    .accessibilityIdentifier("composer-poll-image-preview-done")
                }
              }
          }
        }
    }

    func pickerLifecycle<Content: View>(_ content: Content) -> some View {
      content
        .photosPicker(
          isPresented: $pickingPhotos, selection: $picked,
          maxSelectionCount: choiceImageTarget == nil
            ? max(1, ComposerModel.maximumAttachments - model.attachments.count) : 1,
          matching: choiceImageTarget == nil ? .any(of: [.images, .videos]) : .images,
          preferredItemEncoding: .current
        )
        .fileImporter(
          isPresented: $pickingFiles,
          allowedContentTypes: choiceImageTarget == nil
            ? ComposerFileTypes.allowedContentTypes : ComposerFileTypes.choiceImageContentTypes,
          allowsMultipleSelection: choiceImageTarget == nil
        ) { result in
          handleImportedFiles(result)
        } onCancellation: {
          model.endAttachmentSelection()
        }
        .onChange(of: pickingPhotos) {
          if !pickingPhotos { model.endAttachmentSelection() }
        }
        .onChange(of: picked) {
          importPickedMedia()
        }
    }

    func handleImportedFiles(_ result: Result<[URL], any Error>) {
      model.endAttachmentSelection()
      guard visible else { return }
      switch result {
      case .success(let urls):
        guard !urls.isEmpty else { return }
        let sources = urls.compactMap { url -> ComposerPickedAttachment? in
          guard let type = ComposerFileTypes.contentType(for: url) else { return nil }
          return ComposerPickedAttachment(url: url, contentType: type)
        }
        guard sources.count == urls.count else {
          model.reportAttachmentSelectionFailure()
          return
        }
        if let id = choiceImageTarget {
          guard sources.count == 1, let source = sources.first else {
            model.reportAttachmentSelectionFailure()
            return
          }
          importingTask = Task {
            await model.addPollChoiceImage(
              from: source.url, contentType: source.contentType, for: id)
          }
        } else {
          importingTask = Task { await model.addAttachments(sources) }
        }
      case .failure(let error):
        let failure = error as NSError
        if failure.domain != NSCocoaErrorDomain || failure.code != NSUserCancelledError {
          model.reportAttachmentSelectionFailure()
        }
      }
    }

    func importPickedMedia() {
      let items = picked
      guard !items.isEmpty else { return }
      picked = []
      model.endAttachmentSelection()
      let choiceID = choiceImageTarget
      importingTask = Task {
        guard !Task.isCancelled, visible else { return }
        if let choiceID {
          guard items.count == 1, let item = items.first else {
            model.reportAttachmentSelectionFailure()
            return
          }
          await model.addPickedPollChoiceImage(for: choiceID) {
            guard let media = try await item.loadTransferable(type: PickedMedia.self) else {
              return nil
            }
            return ComposerPickedAttachment(url: media.url, contentType: media.contentType)
          }
        } else {
          await model.addPickedAttachments(count: items.count) { index in
            guard let media = try await items[index].loadTransferable(type: PickedMedia.self)
            else {
              return nil
            }
            return ComposerPickedAttachment(url: media.url, contentType: media.contentType)
          }
        }
      }
    }

    func importPastedOrDroppedImages(_ providers: [NSItemProvider]) {
      guard !providers.isEmpty else { return }
      let budget = ComposerImageImportBudget(
        maximumCount: ComposerModel.maximumAttachments,
        currentCount: model.attachments.count,
        canAddAttachment: model.canAddAttachment)
      guard budget.accepts(incomingCount: providers.count) else {
        importingTask = Task {
          guard !Task.isCancelled, visible else { return }
          await model.addPickedAttachments(count: providers.count) { _ in nil }
        }
        return
      }
      importingTask = Task {
        guard !Task.isCancelled, visible else { return }
        let copied: [ComposerPickedAttachment?]
        do {
          copied = try await ComposeImagePasteHandler.copyTemporaryImages(from: providers)
        } catch {
          if !Task.isCancelled { model.reportAttachmentSelectionFailure() }
          return
        }
        defer {
          for item in copied.compactMap(\.self) {
            try? FileManager.default.removeItem(at: item.url)
          }
        }
        guard !Task.isCancelled, visible else { return }
        await model.addPickedAttachments(count: copied.count) { index in copied[index] }
      }
    }

    /// Photos, videos and files: the tools' first two and the attachment strip's add menu.
    @ViewBuilder var mediaControls: some View {
      Button {
        if model.beginAttachmentSelection() {
          choiceImageTarget = nil
          pickingPhotos = true
        }
      } label: {
        Label("Add photo or video", systemImage: "photo.on.rectangle").composerTool()
      }
      .disabled(!model.canAddAttachment)
      .accessibilityIdentifier("composer-add-media")
      Button {
        if model.beginAttachmentSelection() {
          choiceImageTarget = nil
          pickingFiles = true
        }
      } label: {
        Label("Add from Files", systemImage: "folder").composerTool()
      }
      .disabled(!model.canAddAttachment)
      .accessibilityIdentifier("composer-add-files")
    }

    var attachmentControls: some View {
      Group {
        mediaControls
        // Shown while it can't be used, only disabled, so the tools keep their places.
        if model.gifSource != nil, !model.isThreadItem, model.target == .newPost {
          Button {
            showingGifPicker = true
          } label: {
            Label {
              Text("Search X GIFs")
            } icon: {
              ComposerGIFGlyph()
            }
            .composerTool()
          }
          .disabled(!model.canAddAttachment)
          .accessibilityIdentifier("composer-gif")
        }
      }
    }

    func requestPost() {
      let text = model.text
      let target = model.target
      let attachments = model.attachments
      let poll = model.poll
      let destination: String
      switch target {
      case .newPost: destination = String(localized: "Post")
      case .reply: destination = String(localized: "Reply") + " " + (model.context?.author ?? "")
      case .quote:
        destination = String(localized: "Quote") + " " + (model.context?.author ?? "")
      case .community(let community): destination = community.name
      }
      let identity = account?.username.map { "@" + $0 } ?? account?.name ?? ""
      let summary =
        identity + "\n" + destination + "\n" + String(text.prefix(180)) + "\n"
        + String(localized: "Attachments: \(attachments.count)")
      postConfirmation.request(
        owner: model.owner, title: String(localized: "Publish post"), message: summary,
        required: preferences?.confirmPost == true && (preferences?.postSendDelay ?? .off) == .off
      ) {
        guard model.canPost, model.text == text, model.target == target,
          model.attachments == attachments, model.poll == poll
        else { return }
        model.requestPost(after: preferences?.postSendDelay ?? .off) { dismissConfirmedPost() }
      }
    }

    func dismissConfirmedPost() {
      guard visible, !model.edited, case .posted(let post) = model.postState else { return }
      if reportedPost != post {
        // Reports the post once, after X confirmed it.
        reportedPost = post
        onConfirmed(model.target, post)
      }
      dismiss()
    }

    func updateMentions() {
      mentions.update(text: model.text, selection: selection, isComposing: isComposing)
    }

    func selectSuggestion(_ candidate: ComposerCandidate) {
      let edit: ComposerTextEdit?
      switch candidate {
      case .person(let person):
        guard let query = mentions.query else { return }
        edit = ComposerText.completing(
          query, username: person.username, in: model.text, selection: selection)
      case .topic(let topic):
        guard let query = mentions.hashtag else { return }
        edit = ComposerText.completing(
          query, topic: topic, in: model.text, selection: selection)
      }
      guard let edit else { return }
      model.text = edit.text
      selection = edit.selection
      editorReplacement = ComposerEditorReplacement(
        text: edit.text, selection: edit.selection, restoreFocus: true)
      mentions.completed(text: edit.text, selection: edit.selection)
    }

    /// Closing keeps the draft: with unsaved changes it first asks whether to save them. The
    /// sheet uses the system close button, which that role describes.
    var closeButton: some View {
      ModalCloseButton(action: close)
    }
    var postTitle: LocalizedStringKey {
      switch model.target {
      case .reply: "Reply"
      default: "Publish"
      }
    }

    var verificationTitle: LocalizedStringKey {
      model.isCommunityDraft ? "Check community post" : "Check posted media"
    }
    var verificationMessage: LocalizedStringKey {
      if model.isCommunityDraft {
        return model.attachments.isEmpty
          ? "X accepted the post, but its author, text and community still need a fresh check. This draft is kept."
          : "X accepted the post, but its author, text, community and media still need a fresh check. This draft is kept."
      }
      return
        "X accepted the post, but its media order and descriptions still need a fresh check. This draft is kept."
    }

    /// What posting will do or did: the characters left, why it cannot yet, and a failure.
    @ViewBuilder var publicationFeedback: some View {
      if model.postState == .posting {
        if let publication = model.publication {
          PublishProgressView(snapshot: publication) { Task { await model.cancelPost() } }
        } else {
          StatusRow(working: Text("Posting…"))
        }
      } else {
        if model.postState == .idle || model.saveState == .failed || model.saveState == .conflict {
          status
        }
        postStatus
      }
    }

    @ViewBuilder var postStatus: some View {
      if model.isThreadItem {
        EmptyView()
      } else if !model.publishingAvailable {
        Text(
          "Posting isn't available for this account. Roost keeps this draft on this device."
        )
        .font(.footnote).foregroundStyle(.secondary)
      } else {
        switch model.postState {
        case .posting: EmptyView()
        case .failed(.publishing)
        where !model.outcomeIsUnknown:
          // Nothing reached X, or X refused with a complete answer: both leave the draft
          // editable again, and only the refusal carries codes.
          if let publication = model.publication, !publication.refusalCodes.isEmpty {
            if publication.failureCause == .rateLimited {
              PostingLimitNotice()
            } else {
              StatusRow(
                tone: .failure,
                Text("X refused this post. Your draft is kept and can be sent again.")
              )
              .accessibilityIdentifier("composer-post-refused")
            }
            Text(
              "Refusal codes: \(publication.refusalCodes.map(String.init).joined(separator: ", "))"
            )
            .font(.footnote).foregroundStyle(.secondary)
          } else {
            StatusRow(tone: .failure, Text("The post wasn't sent. Your draft is kept."))
              .accessibilityIdentifier("composer-post-failed")
          }
        case .failed(.publishing):
          if model.publication?.failureCause == .rateLimited { PostingLimitNotice() }
          StatusRow(tone: .unknown, Text("The result is unconfirmed."))
            .accessibilityIdentifier("composer-post-failed")
          if let onReviewProfile {
            Button("View my profile") {
              guard !reviewingProfile else { return }
              UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
              reviewingProfile = true
              Task {
                defer { reviewingProfile = false }
                if await model.prepareForPublicationReview(), visible { onReviewProfile() }
              }
            }
            .disabled(!model.canReviewPublication || reviewingProfile)
            .accessibilityIdentifier("composer-review-profile")
          }
          Button("I checked my profile; the post is absent") {
            reviewedAttempt = model.publication?.publicationAttempt
            confirmingNotSent = true
          }
          .disabled(reviewingProfile || model.saveState == .saving)
          .accessibilityIdentifier("composer-confirm-unsent")
        case .failed(.uploading):
          StatusRow(
            tone: .failure,
            Text("An attachment couldn't be uploaded, so nothing was posted. Your draft is kept.")
          )
          .accessibilityIdentifier("composer-post-failed")
        case .failed(.metadata):
          StatusRow(
            tone: .failure,
            Text("A photo description wasn't confirmed, so nothing was posted. Your draft is kept.")
          )
          .accessibilityIdentifier("composer-post-failed")
        case .needsVerification, .failed(.verifying):
          StatusRow(tone: .unknown, Text(verificationMessage))
            .accessibilityIdentifier("composer-media-unverified")
          Button(verificationTitle) {
            Task { if await model.confirmPostedPost() { dismissConfirmedPost() } }
          }
          .disabled(!model.canConfirmPostedPost)
          .accessibilityIdentifier("composer-confirm-media")
        case .failed:
          StatusRow(tone: .failure, Text("The post wasn't sent. Your draft is kept."))
            .accessibilityIdentifier("composer-post-failed")
        case .cancelled:
          Text("Posting stopped before the post was sent. Your draft is kept.")
            .foregroundStyle(.secondary)
        case .interrupted:
          StatusRow(
            tone: .failure,
            Text("Upload time ended. Nothing was posted; your draft is kept. Retry when ready."))
        case .posted:
          StatusRow(tone: .success, Text("Post confirmed"))
          if model.edited {
            Text("This draft was already posted. Copy any new edits into a new draft.")
              .font(.footnote).foregroundStyle(.secondary)
          }
        case .confirmedEarlier:
          Text(
            "An earlier version was posted. Your edited draft is kept; copy it into a new draft to post it."
          )
          .font(.footnote).foregroundStyle(.secondary)
        case .idle: EmptyView()
        }
      }
    }

    @ViewBuilder var attachmentStatus: some View {
      if model.hasMixedAnimatedAttachments {
        StatusRow(tone: .unknown, Text(unsupportedMixedMessage))
      } else if model.hasUnsupportedAttachments {
        StatusRow(
          tone: .unknown,
          Text("This attachment can't be posted from Roost yet. Remove it to post."))
      }
    }

    var unsupportedMixedMessage: String {
      if model.isCommunityDraft {
        return model.communityMediaHelp
      }
      let maximum = model.mediaPolicy.maximumPhotoVideoAttachmentCount(for: model.target)
      if maximum > 0 {
        if maximum == 4 {
          return String(
            localized:
              "Use up to three photos and one video, photos only, or one video or GIF. Other combinations stay in your draft."
          )
        }
        return String(
          localized:
            "Use one photo and one video, photos only, or one video or GIF. Other combinations stay in your draft."
        )
      }
      return String(
        localized: "A video or GIF can be posted on its own. Remove the other attachments to post.")
    }

    func close() {
      guard !model.importing, !model.selectingAttachments, !model.handedOffToThread, !closing
      else { return }
      // Closing during the hold before sending would silently stop the post.
      if model.sendDelay.isWaiting || model.sendDelay.phase == .paused {
        confirmingStopSend = true
      } else if model.needsCloseConfirmation {
        focusedPollChoice = nil
        UIApplication.shared.sendAction(
          #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        confirmingClose = true
      } else {
        if model.edited { model.abandonChanges() }
        dismissClearOfKeyboard()
      }
    }

    /// An editor that shrinks back into the New post button lets the keyboard fall first, so
    /// the keyboard never covers the shrinking page; an ordinary sheet slides down with it.
    func dismissClearOfKeyboard() {
      guard zoomsFromButton, editorFocused || focusedPollChoice != nil else {
        dismiss()
        return
      }
      closing = true
      Task { @MainActor in
        await ComposerKeyboardHandoff.resign {
          UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        dismiss()
      }
    }
    var title: LocalizedStringKey {
      if model.isThreadItem { return "Thread part" }
      if editingSavedDraft { return "Edit draft" }
      switch model.target {
      case .reply: return "Reply"
      case .quote: return "Quote"
      case .newPost: return "New post"
      case .community: return "Community post"
      }
    }

    /// What the empty editor invites: a reply or a quote names what is being written, as X does.
    nonisolated static func placeholder(for target: DraftTarget) -> LocalizedStringResource {
      switch target {
      case .newPost: "What would you like to share?"
      case .reply: "Post your reply"
      case .quote: "Add a comment"
      case .community: "Share with this community…"
      }
    }

    /// A reply's text, attachments and suggestions sit in the name column beside the account's
    /// avatar, under "Replying to", the way a thread's parts do; at accessibility sizes the
    /// header stacks, so the text keeps the whole column.
    var replyBodyIndent: CGFloat {
      guard isReplying, !dynamicType.isAccessibilitySize else { return 0 }
      return ReadingStyle.avatar + ReadingLayout(display.density).columnSpacing
    }
    /// Short of height, the identity moves into the navigation bar while the text is edited, and
    /// at accessibility sizes also while the post waits before sending, so the editor or the
    /// wait's buttons keep the room.
    var compactAccountIdentity: Bool {
      dynamicType.isAccessibilitySize
        ? editorFocused || model.sendDelay.showsFeedback
        : editorFocused && verticalSizeClass == .compact
    }
    @ViewBuilder var compactAccountHeader: some View {
      let identity = account?.owner == model.owner ? account : nil
      if let username = identity?.username {
        Text("@\(username)").font(ReadingStyle.metadata).lineLimit(1)
          .accessibilityIdentifier("composer-account-username")
      } else {
        Text(identity?.name ?? String(localized: "Your account")).font(ReadingStyle.metadata)
          .lineLimit(1)
          .accessibilityIdentifier("composer-account-name")
      }
    }
    var accountHeader: some View {
      ComposerAccountHeader(account: account, owner: model.owner)
    }
    /// A saved draft says so in the title's subtitle until the next edit.
    var savedSubtitle: Text? {
      model.saveState == .saved && !model.edited ? Text("Draft saved") : nil
    }
    /// The page's status bar: posting under way, or something the writer has to act on. Saving
    /// and a saved draft are the title's subtitle instead (`savingStatus`), so typing never
    /// moves the text.
    var showsFeedbackBar: Bool {
      switch model.saveState {
      case .conflict, .failed: return true
      default: break
      }
      if !model.publishingAvailable && !model.isThreadItem { return true }
      switch model.postState {
      case .idle: return false
      default: return true
      }
    }
    @ViewBuilder var status: some View {
      switch model.saveState {
      case .conflict:
        StatusRow(
          tone: .failure,
          Text(
            "This draft was changed elsewhere. Your text is still here; close and reopen the draft to continue."
          )
        )
        .accessibilityIdentifier("composer-save-conflict")
      case .failed:
        StatusRow(tone: .failure, Text("The draft could not be saved. Your text is still here."))
          .accessibilityIdentifier("composer-save-failed")
      default: EmptyView()
      }
    }

    func handlePollChoiceIDsChanged(
      previous: [UUID]?, current: [UUID]?, proxy: ScrollViewProxy
    ) {
      guard let previous, previous.count >= 2, let current, !current.isEmpty else { return }
      if current.count > previous.count,
        let added = current.last(where: { !previous.contains($0) })
      {
        // Moving the keyboard into the new choice scrolls to it (`onChange(of:
        // focusedPollChoice)`); only a choice that already had it is scrolled to here.
        if focusedPollChoice != added {
          focusedPollChoice = added
        } else {
          scrollToPollChoice(added, proxy: proxy)
        }
      } else if current.count < previous.count,
        let focused = focusedPollChoice, !current.contains(focused),
        let next = ComposerPollFocusPolicy.nextFocusedChoiceAfterRemoval(
          removingID: focused, focusedID: focused, choiceIDs: previous)
      {
        focusedPollChoice = next
      }
    }

    /// One visible move to a choice: once the choice it follows has been laid out (a choice
    /// just added), then a correction without animation after that move, for a keyboard or
    /// status that changed the viewport meanwhile; it does nothing when the move landed.
    func scrollToPollChoice(_ id: UUID, proxy: ScrollViewProxy) {
      let anchor = ComposerPollSection.choiceScrollAnchor(id)
      Task { @MainActor in
        await Task.yield()
        guard focusedPollChoice == id else { return }
        withAnimation(ReadingStyle.scroll(reduced: reduceMotion)) {
          proxy.scrollTo(anchor, anchor: .top)
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard focusedPollChoice == id else { return }
        proxy.scrollTo(anchor, anchor: .top)
      }
    }
  }
#endif
