#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import SwiftUI

  /// The shell's actions behind values that keep their identity across its body passes. Each
  /// pass stores its newest closures here, and the openers handed to the pages forward to them:
  /// like `RouteOpener`, they stay equal, so a pass of the shell redraws no page that reads them,
  /// and a press always runs what the latest pass described.
  @MainActor final class ShellActions {
    var compose: @MainActor (DraftTarget, ComposeContext) -> Void = { _, _ in }
    var composeVideo: @MainActor (DraftVideoSource, ComposeContext) -> Void = { _, _ in }
    var exportPost: @MainActor (PostRowModel, PostImageTranslation?) -> Void = { _, _ in }
    var mediaSaved: @MainActor (MediaSavePresentation) -> Void = { _ in }
    var manage: (PostManagementRequest) -> Void = { _ in }
    var hiddenReplies: (HiddenReplyTarget) -> Void = { _ in }
    var report: (PostManagementTarget) -> Void = { _ in }
    var browse: @MainActor (URL) -> Void = { _ in }
    var listMembership: (UserRowModel) -> Void = { _ in }
    var delete: @MainActor (PostRowModel) async -> Bool = { _ in false }

    private(set) lazy var composeOpener = ComposeOpener(
      open: { [weak self] in self?.compose($0, $1) },
      openWithVideo: { [weak self] in self?.composeVideo($0, $1) })
    private(set) lazy var exportOpener = PostImageExportAction { [weak self] in
      self?.exportPost($0, $1)
    }
    private(set) lazy var mediaSaveFeedback = MediaSaveFeedback { [weak self] in
      self?.mediaSaved($0)
    }
    private(set) lazy var hiddenReplyPresentation = HiddenReplyPresentation { [weak self] in
      self?.hiddenReplies($0)
    }
    private(set) lazy var reportPresentation = PostReportPresentation { [weak self] in
      self?.report($0)
    }
    private(set) lazy var browserOpener = BrowserOpener { [weak self] in self?.browse($0) }
    private(set) lazy var listMembershipPresentation = ListMembershipPresentation {
      [weak self] in self?.listMembership($0)
    }
    private(set) lazy var deleteAction = DeletePostAction { [weak self] in
      await self?.delete($0) ?? false
    }
    /// One value per combination of sections the page can change.
    private var managementPresentations: [[Bool]: PostManagementPresentation] = [:]
    func managementPresentation(pins: Bool, replies: Bool, disclosures: Bool)
      -> PostManagementPresentation
    {
      let key = [pins, replies, disclosures]
      if let existing = managementPresentations[key] { return existing }
      let made = PostManagementPresentation(
        pins: pins, replies: replies, disclosures: disclosures
      ) { [weak self] in self?.manage($0) }
      managementPresentations[key] = made
      return made
    }
  }
#endif
