#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import SwiftUI

  /// The shell's actions behind values that keep their identity across its body passes. The view
  /// tree owns the current pass's `Handlers`, while `ShellActions` keeps only a weak reference to
  /// it so the `@State` slot and environment scopes cannot form a retain cycle or retain scene
  /// navigation and services after the shell leaves the view tree. The openers handed to pages
  /// forward weakly through `ShellActions`: like `RouteOpener`, they stay equal so a pass of the
  /// shell redraws no page that reads them, and a press always runs what the latest pass described.
  @MainActor final class ShellActions {
    @MainActor final class Handlers {
      let id = UUID()
      let compose: @MainActor (DraftTarget, ComposeContext) -> Void
      let composeVideo: @MainActor (DraftVideoSource, ComposeContext) -> Void
      let exportPost: @MainActor (PostRowModel, PostImageTranslation?) -> Void
      let mediaSaved: @MainActor (MediaSavePresentation) -> Void
      let manage: (PostManagementRequest) -> Void
      let hiddenReplies: (HiddenReplyTarget) -> Void
      let report: (PostManagementTarget) -> Void
      let browse: @MainActor (URL) -> Void
      let listMembership: (UserRowModel) -> Void
      let delete: @MainActor (PostRowModel) async -> Bool

      init(
        compose: @escaping @MainActor (DraftTarget, ComposeContext) -> Void = { _, _ in },
        composeVideo: @escaping @MainActor (DraftVideoSource, ComposeContext) -> Void = { _, _ in },
        exportPost: @escaping @MainActor (PostRowModel, PostImageTranslation?) -> Void = { _, _ in
        },
        mediaSaved: @escaping @MainActor (MediaSavePresentation) -> Void = { _ in },
        manage: @escaping (PostManagementRequest) -> Void = { _ in },
        hiddenReplies: @escaping (HiddenReplyTarget) -> Void = { _ in },
        report: @escaping (PostManagementTarget) -> Void = { _ in },
        browse: @escaping @MainActor (URL) -> Void = { _ in },
        listMembership: @escaping (UserRowModel) -> Void = { _ in },
        delete: @escaping @MainActor (PostRowModel) async -> Bool = { _ in false }
      ) {
        self.compose = compose
        self.composeVideo = composeVideo
        self.exportPost = exportPost
        self.mediaSaved = mediaSaved
        self.manage = manage
        self.hiddenReplies = hiddenReplies
        self.report = report
        self.browse = browse
        self.listMembership = listMembership
        self.delete = delete
      }
    }

    weak var handlers: Handlers?

    func bind(_ handlers: Handlers) {
      self.handlers = handlers
    }

    private(set) lazy var composeOpener = ComposeOpener(
      open: { [weak self] in self?.handlers?.compose($0, $1) },
      openWithVideo: { [weak self] in self?.handlers?.composeVideo($0, $1) })
    private(set) lazy var exportOpener = PostImageExportAction { [weak self] in
      self?.handlers?.exportPost($0, $1)
    }
    private(set) lazy var mediaSaveFeedback = MediaSaveFeedback { [weak self] in
      self?.handlers?.mediaSaved($0)
    }
    private(set) lazy var hiddenReplyPresentation = HiddenReplyPresentation { [weak self] in
      self?.handlers?.hiddenReplies($0)
    }
    private(set) lazy var reportPresentation = PostReportPresentation { [weak self] in
      self?.handlers?.report($0)
    }
    private(set) lazy var browserOpener = BrowserOpener { [weak self] in
      self?.handlers?.browse($0)
    }
    private(set) lazy var listMembershipPresentation = ListMembershipPresentation {
      [weak self] in self?.handlers?.listMembership($0)
    }
    private(set) lazy var deleteAction = DeletePostAction { [weak self] in
      guard let delete = self?.handlers?.delete else { return false }
      return await delete($0)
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
      ) { [weak self] in self?.handlers?.manage($0) }
      managementPresentations[key] = made
      return made
    }
  }

  /// Keeps the latest pass's `ShellActions.Handlers` alive for the view node's lifetime and binds
  /// the weak slot on `ShellActions` when SwiftUI installs or updates the pass. Returning `content`
  /// unmodified lets SwiftUI short-circuit `ViewModifier.body` (`Body == Content`), so the binding
  /// attaches an `onChange` hook to ensure every installed pass binds its handlers.
  struct ShellActionsAnchor: ViewModifier {
    let actions: ShellActions
    let handlers: ShellActions.Handlers

    func body(content: Content) -> some View {
      let _ = actions.bind(handlers)
      content.onChange(of: handlers.id, initial: true) {
        actions.bind(handlers)
      }
    }
  }
#endif
