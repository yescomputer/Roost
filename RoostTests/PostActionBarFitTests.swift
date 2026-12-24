import RoostDomain
import RoostIdentity
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

/// The native bar writes counts in whole units only in a row too narrow for them, and takes the
/// usual form back in a wider one; VoiceOver keeps the usual form throughout.
@Suite(.serialized)
@MainActor
struct PostActionBarFitTests {
  private let owner = AccountRef(id: AccountID(userID: "action-bar-fit"), sessionGeneration: 1)

  private var post: PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: "SYNTHETIC-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "SYNTHETIC-author"), name: "Author", username: "author",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString("A post"), createdAt: .now,
      counts: [
        .replies: 348, .reposts: 12_300, .likes: 120_000, .views: 1_280_000, .bookmarks: 12_300,
      ], media: [], quote: nil, repostedBy: nil, article: nil, available: true)
  }

  private func texts(_ view: UIView) -> [String] {
    view.subviews.flatMap { child -> [String] in
      guard !child.isHidden else { return [] }
      if let label = child as? UILabel { return label.text.map { [$0] } ?? [] }
      return texts(child)
    }
  }

  @Test func countsShortenOnlyInARowTooNarrowForThem() throws {
    let bar = NativePostActionBarView()
    let usual = bar.configure(
      post: post, preferences: nil, interactions: nil, confirmation: nil, compose: nil,
      canExportImage: false, countSize: 13, locale: Locale(identifier: "zh-Hans"), isRTL: false,
      callbacks: .init(
        openReply: { _, _ in }, openQuote: { _, _ in }, presentShare: { _, _ in },
        exportImage: { _ in }))
    #expect(usual.map(\.action) == [.reply, .repost, .like, .bookmark, .views])
    // A 402 pt phone's row keeps every count as it is.
    #expect(bar.fit(width: 314) == usual)
    #expect(texts(bar).filter { $0 == "1.2万" }.count == 2)
    // A 375 pt phone's row drops the decimals, and every action is still on screen.
    let short = bar.fit(width: 287)
    #expect(texts(bar).filter { $0 == "1万" }.count == 2)
    let frames = PostActionBarGeometry.itemFrames(
      sizes: short.map(\.size), trailing: short.map { PostActionBarGeometry.trails($0.action) },
      pitch: PostActionBarGeometry.pitch(metadataSize: 13), availableWidth: 287)
    #expect(!frames.overflowsHorizontally)
    let views = try #require(bar.subviews.first { $0.accessibilityIdentifier == "post-views" })
    #expect(views.accessibilityValue == "128万")
    // Turned to a wider row, the usual form is back.
    #expect(bar.fit(width: 600) == usual)
  }
}
