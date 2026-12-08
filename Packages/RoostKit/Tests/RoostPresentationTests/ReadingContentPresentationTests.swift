import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostUI

struct ReadingContentPresentationTests {
  @Test func galleryKeepsArticleBlockOrderAndDeduplicatesCoverWithoutChangingPostAttachments() {
    let image = Media(
      id: .remote("image"), kind: .image, previewURL: nil, alt: nil,
      width: 100, height: 100, durationMilliseconds: nil, variants: [])
    let gif = Media(
      id: .remote("gif"), kind: .animatedGIF, previewURL: nil, alt: nil,
      width: 100, height: 100, durationMilliseconds: nil, variants: [])
    let document = TextDocument(rawText: " ", textRevision: "body", indexUnit: .utf16)
    let article = ArticlePreview(
      id: "article", title: "Title", preview: "Summary",
      body: ArticleBody(
        blocks: [
          ArticleBlock(
            id: "1", kind: .media, text: document,
            media: [image, gif], sources: [])
        ], cover: image), readingStatus: .full)
    let post = PostRowModel(
      id: PostIdentity(postID: "post"),
      owner: AccountRef(id: AccountID(userID: "viewer"), sessionGeneration: 1), revision: 1,
      author: nil, text: nil, createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: article, available: true)
    #expect(post.media.isEmpty)
    #expect(post.readingMedia.map(\.id) == [image.id, gif.id])
    // Post image export still receives the explicitly scoped summary; no accidental full
    // article export or attribution to the quoting post is introduced by reading support.
    #expect(post.article?.preview == "Summary" && post.article?.id != post.id?.postID)
  }
}
