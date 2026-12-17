import Foundation
public import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText

#if canImport(UIKit)
  import SwiftUI
  import UIKit
#endif

/// Pure eligibility check for turning an unsaved new post into the first part of a thread.
/// Kept aligned with `ThreadPublishCoordinator.isItemSupported` and `PublicationPlan` so the
/// composer never converts an attachment shape that thread publishing rejects.
public nonisolated enum ComposerThreadContinuationPolicy {
  public nonisolated struct Input: Sendable, Equatable {
    public var isThreadItem: Bool
    public var target: DraftTarget
    public var isSavedDraft: Bool
    public var text: String
    public var attachments: [DraftAttachment]
    public var hasPoll: Bool
    public var hasDefaultOptions: Bool
    public var hasScheduleDate: Bool
    public var hasVideoSource: Bool
    public var isPostIdle: Bool
    public var isSaving: Bool
    public var isImporting: Bool
    public var isSelectingAttachments: Bool
    public var isEditingMedia: Bool
    public var isMovingToX: Bool
    public var isCheckingPublication: Bool
    public var isMediaIntentLocked: Bool
    public var isSendDelayLocked: Bool
    public var hasHandedOff: Bool
    public var threadMediaPolicy: PostMediaPolicy
    public var uploads: PostUploadAvailability

    public init(
      isThreadItem: Bool = false,
      target: DraftTarget = .newPost,
      isSavedDraft: Bool = false,
      text: String = "",
      attachments: [DraftAttachment] = [],
      hasPoll: Bool = false,
      hasDefaultOptions: Bool = true,
      hasScheduleDate: Bool = false,
      hasVideoSource: Bool = false,
      isPostIdle: Bool = true,
      isSaving: Bool = false,
      isImporting: Bool = false,
      isSelectingAttachments: Bool = false,
      isEditingMedia: Bool = false,
      isMovingToX: Bool = false,
      isCheckingPublication: Bool = false,
      isMediaIntentLocked: Bool = false,
      isSendDelayLocked: Bool = false,
      hasHandedOff: Bool = false,
      threadMediaPolicy: PostMediaPolicy = .ordinary,
      uploads: PostUploadAvailability = PostUploadAvailability(gif: true, video: true)
    ) {
      self.isThreadItem = isThreadItem
      self.target = target
      self.isSavedDraft = isSavedDraft
      self.text = text
      self.attachments = attachments
      self.hasPoll = hasPoll
      self.hasDefaultOptions = hasDefaultOptions
      self.hasScheduleDate = hasScheduleDate
      self.hasVideoSource = hasVideoSource
      self.isPostIdle = isPostIdle
      self.isSaving = isSaving
      self.isImporting = isImporting
      self.isSelectingAttachments = isSelectingAttachments
      self.isEditingMedia = isEditingMedia
      self.isMovingToX = isMovingToX
      self.isCheckingPublication = isCheckingPublication
      self.isMediaIntentLocked = isMediaIntentLocked
      self.isSendDelayLocked = isSendDelayLocked
      self.hasHandedOff = hasHandedOff
      self.threadMediaPolicy = threadMediaPolicy
      self.uploads = uploads
    }
  }

  public static func canContinue(_ input: Input) -> Bool {
    guard !input.isThreadItem,
      input.target == .newPost,
      !input.isSavedDraft,
      !input.hasPoll,
      input.hasDefaultOptions,
      !input.hasScheduleDate,
      !input.hasVideoSource,
      input.isPostIdle,
      !input.isSaving,
      !input.isImporting,
      !input.isSelectingAttachments,
      !input.isEditingMedia,
      !input.isMovingToX,
      !input.isCheckingPublication,
      !input.isMediaIntentLocked,
      !input.isSendDelayLocked,
      !input.hasHandedOff
    else { return false }

    let hasText = !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    guard hasText || !input.attachments.isEmpty else { return false }

    return supportsThreadAttachments(
      input.attachments, mediaPolicy: input.threadMediaPolicy, uploads: input.uploads)
  }

  /// Checks whether the attachment list can live on the first item of a thread and still pass
  /// `ThreadPublishCoordinator.isItemSupported` and `PublicationPlan.evaluate(isThreadItem: true)`.
  public static func supportsThreadAttachments(
    _ attachments: [DraftAttachment],
    mediaPolicy: PostMediaPolicy,
    uploads: PostUploadAvailability
  ) -> Bool {
    guard !attachments.isEmpty else { return true }
    // X GIF search items (`isRemote`) and photo people tags require non-plain creation intents
    // that thread publishing refuses before any upload starts.
    if attachments.contains(where: { $0.isRemote || !$0.tags.isEmpty }) {
      return false
    }
    guard mediaPolicy.permits(attachments, target: .newPost) else { return false }
    return attachments.allSatisfy { attachment in
      uploads.category(attachment, .post) != nil
        && (PhotoAltText.normalized(attachment.altText) == nil
          || PhotoAltText.supports(attachment.contentType))
    }
  }
}

extension ComposerModel {
  /// Whether this unsaved new post can convert into the first part of a thread without losing
  /// text, attachments or metadata, and without producing a thread shape publishing rejects.
  public var canContinueAsThread: Bool {
    ComposerThreadContinuationPolicy.canContinue(
      ComposerThreadContinuationPolicy.Input(
        isThreadItem: isThreadItem,
        target: target,
        isSavedDraft: draft.revision != nil,
        text: text,
        attachments: attachments,
        hasPoll: poll != nil,
        hasDefaultOptions: options.isDefault,
        hasScheduleDate: scheduleDate != nil,
        hasVideoSource: videoSource != nil,
        isPostIdle: postState == .idle,
        isSaving: saveState == .saving,
        isImporting: importing,
        isSelectingAttachments: selectingAttachments,
        isEditingMedia: editingMedia,
        isMovingToX: movingToX,
        isCheckingPublication: checkingPublication,
        isMediaIntentLocked: mediaIntentLocked,
        isSendDelayLocked: sendDelay.locksEditing,
        hasHandedOff: handedOffToThread,
        threadMediaPolicy: threadMediaPolicy,
        uploads: uploads
      ))
  }

  /// Transfers ownership of the current text and local attachments into a fresh, unsaved
  /// `ThreadDraft` without re-encoding or deleting the underlying files. Subsequent teardown of
  /// this composer cannot delete the handed-off attachment files.
  public func continueAsThread() -> ThreadDraft? {
    guard canContinueAsThread else { return nil }
    handedOffToThread = true
    let first = Draft(
      owner: owner.id, target: .newPost, text: text, attachments: attachments)
    let second = Draft(owner: owner.id, target: .newPost, text: "")
    return ThreadDraft(owner: owner.id, items: [first, second])
  }
}

#if canImport(UIKit)
  /// A new, unsaved post with text and/or thread-compatible attachments can grow into a thread
  /// where it is being written. It stays in the tools and is only disabled while the post can't
  /// continue, so the tools don't move as the text changes. Kept in its own view so only it
  /// follows the text.
  struct ComposerContinueAsThreadButton: View {
    let model: ComposerModel
    /// Secondary in the folded insert menu, an icon in the regular tools.
    let inMenu: Bool
    let action: () -> Void
    @State private var continued = 0
    @Environment(\.readingServices.preferences) private var preferences

    var body: some View {
      Group {
        if inMenu {
          Button("Continue as Thread", systemImage: "plus.bubble", action: trigger)
        } else {
          Button(action: trigger) {
            Label("Continue as Thread", systemImage: "plus.bubble").labelStyle(.iconOnly)
              .composerTool()
          }
          .accessibilityShowsLargeContentViewer()
        }
      }
      .disabled(!model.canContinueAsThread)
      .accessibilityIdentifier("composer-continue-thread")
      .sensoryFeedback(trigger: continued) { _, _ in
        preferences?.haptics == false ? nil : .impact(weight: .light)
      }
    }

    private func trigger() {
      // Commit any active marked text before handing off the body and attachment descriptions.
      UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      continued += 1
      action()
    }
  }
#endif
