import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

/// A reply is written beside the account's avatar, under "Replying to", as a thread's parts are;
/// a new post keeps the whole column under its header.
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

  /// The editor's leading edge in a window, for a composer of `target`.
  private func editorMinX(_ target: DraftTarget) async throws -> CGFloat {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-reply-layout"), sessionGeneration: 1)
    let database = try await PersistenceActor.open(inMemory: true)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = ComposerModel(
      owner: owner, draft: Draft(owner: owner.id, target: target, text: ""),
      drafts: DraftStore(persistence: database), attachments: AttachmentStore(root: root))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ComposerView(model: model)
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
    return editor.convert(editor.bounds, to: window).minX
  }

  @Test(.timeLimit(.minutes(1)))
  func replyTextStartsInTheNameColumn() async throws {
    let post = try await editorMinX(.newPost)
    let reply = try await editorMinX(.reply(PostIdentity(postID: "SYNTHETIC-parent")))
    let density = EnvironmentValues().readingDisplay.density
    let column = ReadingStyle.avatar + ReadingLayout(density).columnSpacing
    #expect(abs(reply - post - column) < 1, "reply \(reply), new post \(post)")
  }

  @Test func emptyEditorInvitesWhatIsBeingWritten() {
    let parent = PostIdentity(postID: "SYNTHETIC-parent")
    #expect(ComposerView.placeholder(for: .reply(parent)).key == "Post your reply")
    #expect(ComposerView.placeholder(for: .quote(parent)).key == "Add a comment")
    #expect(ComposerView.placeholder(for: .newPost).key == "What would you like to share?")
  }
}
