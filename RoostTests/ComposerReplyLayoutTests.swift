import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

/// Every post is written beside the account's avatar from its first line, as a thread's parts
/// are, with no name line above the text; a reply adds "Replying to" over the text in the same
/// column.
@Suite(.serialized)
@MainActor
struct ComposerReplyLayoutTests {
  private func textView(in view: UIView) -> UITextView? {
    if let textView = view as? UITextView { return textView }
    for subview in view.subviews {
      if let found = textView(in: subview) { return found }
    }
    return nil
  }

  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-reply-layout"), sessionGeneration: 1)

  private func model(
    _ target: DraftTarget, options: DraftPostOptions = DraftPostOptions(), root: URL
  ) async throws -> ComposerModel {
    let database = try await PersistenceActor.open(inMemory: true)
    var draft = Draft(owner: Self.owner.id, target: target, text: "")
    draft.options = options
    return ComposerModel(
      owner: Self.owner, draft: draft,
      drafts: DraftStore(persistence: database), attachments: AttachmentStore(root: root))
  }

  private func temporaryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  /// The editor's leading edge from the composer's own leading edge, for a composer of `target`.
  private func editorMinX(_ target: DraftTarget) async throws -> CGFloat {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = try await model(target, root: root)
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ComposerView(model: composer)
        .frame(width: 440, height: 700)
        .fixedSize()
        .environment(\.dynamicTypeSize, .large))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await waitForNativeFrame {
      guard let editor = textView(in: window) else { return false }
      return editor.window != nil && editor.bounds.width > 0
    }
    let editor = try #require(textView(in: window))
    // The 440 pt composer is centred in the window.
    let composerMinX = (window.bounds.width - 440) / 2
    return editor.convert(editor.bounds, to: window).minX - composerMinX
  }

  @Test(.timeLimit(.minutes(1)))
  func everyPostIsWrittenBesideTheAvatar() async throws {
    let post = try await editorMinX(.newPost)
    let reply = try await editorMinX(.reply(PostIdentity(postID: "SYNTHETIC-parent")))
    let density = EnvironmentValues().readingDisplay.density
    let column = ReadingStyle.pageInset + ReadingStyle.avatar + ReadingLayout(density).columnSpacing
    #expect(abs(post - column) < 1, "new post \(post), column \(column)")
    #expect(abs(reply - post) < 1, "reply \(reply), new post \(post)")
  }

  /// Folded, the options row says what differs from a plain post, the community first, so a
  /// post bound for a community says where it goes without opening the options.
  @Test func foldedOptionsNameWhatDiffers() async throws {
    let root = try temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let plain = try await model(.newPost, root: root)
    #expect(ComposerOptionsSection.summary(for: plain) == nil)
    let disclosed = try await model(
      .newPost, options: DraftPostOptions(madeWithAI: true), root: root)
    #expect(ComposerOptionsSection.summary(for: disclosed) == String(localized: "Made with AI"))
    let community = try await model(
      .community(CommunityDraftTarget(id: "SYNTHETIC-community", name: "Swift", broadcast: true)),
      root: root)
    let summary = try #require(ComposerOptionsSection.summary(for: community))
    #expect(summary.hasPrefix("Swift"), "\(summary)")
  }

  @Test func emptyEditorInvitesWhatIsBeingWritten() {
    let parent = PostIdentity(postID: "SYNTHETIC-parent")
    #expect(ComposerView.placeholder(for: .reply(parent)).key == "Post your reply")
    #expect(ComposerView.placeholder(for: .quote(parent)).key == "Add a comment")
    #expect(ComposerView.placeholder(for: .newPost).key == "What would you like to share?")
  }
}
