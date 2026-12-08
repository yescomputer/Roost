import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ProfileArticleTests {
  private let profile: NormalizationProfile

  init() throws {
    profile = try NormalizationProfile(
      name: "profile-articles", version: 1,
      timelinePath: ["user", "result", "timeline", "timeline"], indexUnit: .unicodeScalar)
  }

  private let query = QueryIdentity(
    account: AccountID(userID: "viewer"), timeline: .user, owner: "public-author",
    child: "articles")

  @Test func observedPagesKeepDistinctPostsAndDoNotInventFullArticleBodies() async throws {
    var identities: Set<PostIdentity> = []
    for (name, direction) in [
      ("articles-first-web", LoadDirection.refresh), ("articles-older-web", .append),
    ] {
      let batch = try await TimelineNormalizer.normalize(
        fixture(name), profile: profile,
        context: NormalizationContext(
          query: query, direction: direction, responseRevision: "fixture"))
      #expect(batch.entities.posts.count == 12)
      #expect(!batch.issues.contains { $0.reason == .unknownType || $0.reason == .missingIdentity })
      for post in batch.entities.posts {
        #expect(identities.insert(post.id).inserted)
        guard case .value(let article) = post.articlePreview else {
          Issue.record("The observed Articles directory supplies one summary per post")
          continue
        }
        #expect(article.readingStatus == .summary && article.body == nil)
      }
      let header = header()
      let combined = try UserProfileNormalizer.combining(
        header, with: batch, reset: direction == .refresh)
      #expect(combined.patch.instructions.contains(.clear) == (direction == .refresh))
      guard case .value(let bottom)? = combined.patch.cursors[.bottom] else {
        Issue.record("The observed page must retain its Bottom cursor")
        continue
      }
      #expect(
        bottom.context
          == UserProfileNormalizer.cursorContext(
            UserIdentity(userID: "public-author"), section: "articles"))
    }
    #expect(identities.count == 24)
  }

  @Test func unavailableResponseCannotBecomeAnEmptySuccessfulDirectory() async throws {
    await #expect(throws: NormalizationError.missingTimeline) {
      try await TimelineNormalizer.normalize(
        fixture("articles-unavailable-synthetic"), profile: profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: "fixture"))
    }
  }

  private func header() -> NormalizedBatch {
    var entities = EntityDelta()
    entities.users = [UserPatch(id: UserIdentity(userID: "public-author"), fetchedAt: .now)]
    return NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(query: query, direction: .refresh, instructions: [], cursors: [:]),
      issues: [])
  }

  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-041"))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload", "data"]))
  }
}
