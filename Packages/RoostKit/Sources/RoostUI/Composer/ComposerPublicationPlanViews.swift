import Foundation
import RoostDomain
import RoostText

nonisolated enum ComposerTextCounting {
  static let synchronousByteLimit = 4_096
  static let nonASCIISynchronousByteLimit = 512
  static let nonASCIISynchronousExcessLimit = 320

  /// Link detection can be costly for dense non-ASCII text well below 4 KiB.
  /// Use the difference in encoding lengths to keep ordinary short drafts synchronous.
  static func requiresAsynchronousMeasurement(_ text: String) -> Bool {
    let utf8Count = text.utf8.count
    if utf8Count > synchronousByteLimit { return true }
    guard utf8Count > nonASCIISynchronousByteLimit else { return false }
    return utf8Count - text.utf16.count > nonASCIISynchronousExcessLimit
  }

  /// Evaluates both the edited text and any `DraftVideoSource.compose` suffix without allocating
  /// the composed string unless appending the source URL could cross an async threshold.
  static func requiresAsynchronousMeasurement(
    _ text: String, videoSource: DraftVideoSource?
  ) -> Bool {
    if requiresAsynchronousMeasurement(text) { return true }
    guard let videoSource else { return false }
    let url = videoSource.url.absoluteString
    let maxComposedUTF8Count = text.utf8.count + url.utf8.count + 1
    if maxComposedUTF8Count <= nonASCIISynchronousByteLimit { return false }
    if maxComposedUTF8Count <= synchronousByteLimit,
      text.utf8.count - text.utf16.count + (url.utf8.count - url.utf16.count)
        <= nonASCIISynchronousExcessLimit
    {
      return false
    }
    return requiresAsynchronousMeasurement(videoSource.compose(text))
  }

  @concurrent
  static func measure(_ text: String, using count: @Sendable (String) async -> Int) async -> Int {
    await count(text)
  }
}

/// Everything `PublicationPlan.evaluate` reads, compared before the text is measured again.
nonisolated struct PublicationPlanInputs: Equatable, Sendable {
  static let asynchronousUTF8Threshold = ComposerTextCounting.synchronousByteLimit

  let text: String
  let target: DraftTarget
  let attachments: [DraftAttachment]
  let poll: DraftPoll?
  let options: DraftPostOptions
  let videoSource: DraftVideoSource?
  let creationIntent: DraftCreationIntent
  let hasUnsupportedMediaIntents: Bool
  let isThreadItem: Bool
  let allowsThreadRootOptions: Bool
  let mediaPolicy: PostMediaPolicy
  let hasAnimatedUploader: Bool
  let hasVideoUploader: Bool

  var requiresAsynchronousEvaluation: Bool {
    ComposerTextCounting.requiresAsynchronousMeasurement(text, videoSource: videoSource)
  }

  func evaluate() -> PublicationPlan {
    PublicationPlan.evaluate(
      text: text, target: target, attachments: attachments, poll: poll, options: options,
      videoSource: videoSource, creationIntent: creationIntent,
      hasUnsupportedMediaIntents: hasUnsupportedMediaIntents, isThreadItem: isThreadItem,
      allowsThreadRootOptions: allowsThreadRootOptions, mediaPolicy: mediaPolicy,
      hasAnimatedUploader: hasAnimatedUploader, hasVideoUploader: hasVideoUploader)
  }
}

extension ComposerModel {
  nonisolated struct AsynchronousPublicationPlanTaskID: Equatable, Sendable {
    let ownerID: UUID
    let inputs: PublicationPlanInputs
  }

  /// Non-blocking plan for live editor views: short text evaluates synchronously with zero extra
  /// tasks, while long text stays pending until background evaluation caches the current inputs.
  var displayPublicationPlan: PublicationPlan? {
    let inputs = publicationPlanInputs
    if !inputs.requiresAsynchronousEvaluation { return publicationPlan(for: inputs) }
    _ = publicationPlanRevision
    if let cachedPublicationPlan, cachedPublicationPlan.inputs == inputs {
      return cachedPublicationPlan.plan
    }
    return nil
  }

  var asynchronousPublicationPlanTaskID: AsynchronousPublicationPlanTaskID? {
    guard
      ComposerTextCounting.requiresAsynchronousMeasurement(
        editableText, videoSource: videoSource)
    else {
      return nil
    }
    return AsynchronousPublicationPlanTaskID(
      ownerID: publicationPlanOwnerID, inputs: publicationPlanInputs)
  }

  var displayRemaining: Int? {
    displayPublicationPlan?.remainingCharacters
  }

  var displayCanPost: Bool {
    canPost(using: displayPublicationPlan)
  }

  func displayCanSchedule(now: Date = .now) -> Bool {
    canSchedule(now: now, remainingCharacters: displayRemaining)
  }

  func preparePublicationPlan(for inputs: PublicationPlanInputs) async {
    guard !Task.isCancelled, publicationPlanInputs == inputs else { return }
    if let cachedPublicationPlan, cachedPublicationPlan.inputs == inputs {
      publicationPlanRevision &+= 1
      return
    }
    cachedPublicationPlan = nil
    let evaluator = publicationPlanEvaluator
    do {
      let plan = try await Self.evaluatePublicationPlanInBackground(inputs, using: evaluator)
      guard !Task.isCancelled, publicationPlanInputs == inputs else { return }
      cachedPublicationPlan = (inputs, plan)
      publicationPlanRevision &+= 1
    } catch {
      return
    }
  }

  func clearStalePublicationPlanCache() {
    if let cachedPublicationPlan, cachedPublicationPlan.inputs != publicationPlanInputs {
      self.cachedPublicationPlan = nil
    }
  }

  nonisolated static func defaultPublicationPlanEvaluator(
    _ inputs: PublicationPlanInputs
  ) async throws -> PublicationPlan {
    inputs.evaluate()
  }

  @concurrent
  private static func evaluatePublicationPlanInBackground(
    _ inputs: PublicationPlanInputs,
    using evaluator: @Sendable (PublicationPlanInputs) async throws -> PublicationPlan
  ) async throws -> PublicationPlan {
    try Task.checkCancellation()
    return try await evaluator(inputs)
  }
}

#if canImport(UIKit)
  import RoostIdentity
  import SwiftUI

  /// Keeps long-text publication plans evaluating off the main thread while the editor is visible.
  /// Isolated in its own leaf view so typing does not invalidate `ComposerView` or
  /// `NavigationStack`.
  struct ComposerPublicationPlanObserver: View {
    let model: ComposerModel

    var body: some View {
      let taskID =
        (model.publishingAvailable || model.isThreadItem)
        ? model.asynchronousPublicationPlanTaskID : nil
      Color.clear
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: taskID) {
          guard let taskID else { return }
          await model.preparePublicationPlan(for: taskID.inputs)
        }
    }
  }

  /// The post editor's count reads the text on its own, so typing redraws the count and not
  /// the whole editor. Long text shows a compact spinner of matching height until its background
  /// plan is ready instead of displaying a stale count.
  struct ComposerToolsRemainingCount: View {
    let model: ComposerModel

    var body: some View {
      ComposerRemainingCount(
        remaining: model.displayRemaining, identifier: "composer-remaining", owner: model.owner
      )
      .inEditorTools()
    }
  }

  /// Toolbar primary action isolated from `ComposerView` so typing and async plan updates redraw
  /// only this button. Stays disabled while a long-text plan is pending; tapping still verifies
  /// exact eligibility synchronously.
  struct ComposerPrimaryActionButton: View {
    let model: ComposerModel
    let unsent: UnsentPostsModel?
    let postTitle: LocalizedStringKey
    let requestPost: () -> Void
    let dismiss: () -> Void

    var body: some View {
      // Only a scheduled time goes stale, so only then does the button tick.
      TimelineView(ScheduleCheckTimeline(active: model.scheduleDate != nil)) { _ in
        Button(role: .confirm) {
          switch model.primaryAction {
          case .post: requestPost()
          case .schedule(let date):
            guard let unsent, !unsent.busy, model.canSchedule() else { return }
            Task { if await model.moveToX(using: unsent, at: date) { dismiss() } }
          }
        } label: {
          ComposerPrimaryActionLabel(title: model.scheduleDate == nil ? postTitle : "Schedule")
        }
        .disabled(
          model.scheduleDate == nil
            ? !model.displayCanPost || model.sendDelay.locksEditing
            : unsent?.owner != model.owner || unsent?.busy != false
              || !model.displayCanSchedule()
        )
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityIdentifier("composer-post")
      }
    }
  }
#endif
