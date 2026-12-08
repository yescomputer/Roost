import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostProtocol
import SwiftUI
import Testing

@testable import RoostUI

private protocol InnerSizeReporting {
  static var innerSize: Int { get }
}
extension ScrollViewReader: InnerSizeReporting {
  static var innerSize: Int { MemoryLayout<Content>.size }
}

@MainActor struct ViewStackFootprintTests {
  @Test func rowAndRestrictionModelsKeepReferenceSizedInlineFootprintAndValueSemantics() {
    #expect(MemoryLayout<EffectivePostRestrictions>.size <= 16)
    #expect(MemoryLayout<PostImageContent>.size <= 16)
    #expect(MemoryLayout<QuoteRowModel>.size <= 16)
    #expect(MemoryLayout<PostRowModel>.size <= 16)
    #expect(MemoryLayout<TimelineRowContent>.size <= 512)

    let owner = AccountRef(id: AccountID(userID: "100101"), sessionGeneration: 1)
    let author = UserRowModel(
      id: UserIdentity(userID: "200202"), name: "SYNTHETIC Author", username: "synthetic_author",
      avatar: nil, bio: "SYNTHETIC bio", followers: 10, following: 5, available: true)

    let exportOriginal = PostImageContent(
      id: PostIdentity(postID: "9001"), author: author, text: AttributedString("Quoted body"),
      createdAt: nil, media: [], card: nil, article: nil, available: true, deeperQuote: false)
    var exportCopy = exportOriginal
    exportCopy.incomplete = true
    exportCopy.fallbackAuthor = "SYNTHETIC Fallback"
    #expect(!exportOriginal.incomplete)
    #expect(exportOriginal.fallbackAuthor == nil)
    #expect(exportCopy.incomplete)
    #expect(exportCopy != exportOriginal)

    let quoteOriginal = QuoteRowModel(
      id: PostIdentity(postID: "9001"), author: "SYNTHETIC Author",
      text: AttributedString("Quoted body"), available: true, exportContent: exportOriginal)
    var quoteCopy = quoteOriginal
    quoteCopy.username = "changed_handle"
    quoteCopy.counts[.likes] = 42
    #expect(quoteOriginal.username == nil)
    #expect(quoteOriginal.counts.isEmpty)
    #expect(quoteCopy != quoteOriginal)

    let postOriginal = PostRowModel(
      id: PostIdentity(postID: "9002"), owner: owner, revision: 1, author: author,
      text: AttributedString("Primary post"), createdAt: nil, counts: [.likes: 3], media: [],
      quote: quoteOriginal, repostedBy: nil, article: nil, available: true)
    var postCopy = postOriginal
    postCopy.viewer[.liked] = true
    postCopy.deletedByYou = true
    postCopy.replyHandle = "synthetic_reply"
    #expect(postOriginal.viewer.isEmpty)
    #expect(!postOriginal.deletedByYou)
    #expect(postOriginal.replyHandle == nil)
    #expect(postCopy.viewer[.liked] == true)
    #expect(postCopy.deletedByYou)
    #expect(postCopy != postOriginal)
    #expect(
      postOriginal
        == PostRowModel(
          id: PostIdentity(postID: "9002"), owner: owner, revision: 1, author: author,
          text: AttributedString("Primary post"), createdAt: nil, counts: [.likes: 3], media: [],
          quote: quoteOriginal, repostedBy: nil, article: nil, available: true))
  }

  @Test func timelineAndPostViewsKeepBoundedInlineBodyFootprints() throws {
    let scrollReaderInnerSize = try #require(
      (TimelinePageView.Body.self as? any InnerSizeReporting.Type)?.innerSize)
    #expect(scrollReaderInnerSize <= 256)
    #expect(MemoryLayout<TimelinePostView>.size <= 2048)
    #expect(MemoryLayout<TimelinePostView.Body>.size <= 8192)
    #if canImport(UIKit)
      #expect(MemoryLayout<ReadingShell>.size <= 4096)
      #expect(MemoryLayout<ReadingShell.Body>.size <= 4096)
    #endif
  }
}
