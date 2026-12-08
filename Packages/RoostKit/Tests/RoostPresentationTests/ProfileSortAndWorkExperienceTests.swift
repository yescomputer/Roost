import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostUI

struct ProfileSortAndWorkExperienceTests {
  private let owner = AccountRef(id: AccountID(userID: "viewer"), sessionGeneration: 1)

  private func makePostRow(
    id: String, query: QueryIdentity, likes: Int, reposts: Int = 0, pinned: Bool = false
  ) -> TimelineEntryRow {
    let post = PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil,
      text: AttributedString("Post \(id)"), createdAt: nil,
      counts: [.likes: likes, .reposts: reposts], media: [], quote: nil, repostedBy: nil,
      article: nil, available: true)
    return TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "entry-" + id), pinned: pinned,
      children: [TimelineChildRow(id: "child-" + id, content: .post(post))], occurrences: [])
  }

  @Test func popularSortKeepsHeaderAndPinnedPostsFirstAndOrdersRemainingByEngagement() {
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: "author-1")
    let headerUser = UserRowModel(
      id: UserIdentity(userID: "author-1"), name: "Alice", username: "alice", avatar: nil,
      bio: nil, followers: 100, following: 50, available: true)
    let headerRow = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "header"), pinned: false,
      children: [TimelineChildRow(id: "header", content: .user(headerUser))], occurrences: [])
    let pinned = makePostRow(id: "p-pin", query: query, likes: 1, pinned: true)
    let low = makePostRow(id: "p-low", query: query, likes: 5)
    let high = makePostRow(id: "p-high", query: query, likes: 80, reposts: 20)
    let tieA = makePostRow(id: "p-tie-a", query: query, likes: 30)
    let tieB = makePostRow(id: "p-tie-b", query: query, likes: 30)

    let rows = [headerRow, pinned, low, tieA, high, tieB]
    let latest = ProfilePostSorting.orderedRows(
      rows, sort: .latest, timeline: .user, owner: "author-1")
    #expect(latest.map(\.id.entryID) == rows.map(\.id.entryID))

    let popular = ProfilePostSorting.orderedRows(
      rows, sort: .popular, timeline: .user, owner: "author-1")
    #expect(
      popular.map(\.id.entryID) == [
        "header", "entry-p-pin", "entry-p-high", "entry-p-tie-a", "entry-p-tie-b", "entry-p-low",
      ])
  }

  @Test func normalizerParsesWorkExperienceAndVerificationOpportunistically() async throws {
    let payload: JSONValue = .object([
      "timeline": .object([
        "instructions": .array([
          .object([
            "__typename": .string("TimelineAddEntries"),
            "entries": .array([
              .object([
                "entryId": .string("user-1"),
                "sortIndex": .string("100"),
                "content": .object([
                  "__typename": .string("TimelineTimelineItem"),
                  "itemContent": .object([
                    "__typename": .string("TimelineUser"),
                    "user_results": .object([
                      "result": .object([
                        "__typename": .string("User"),
                        "rest_id": .string("42"),
                        "is_blue_verified": .bool(true),
                        "core": .object([
                          "name": .string("Ada"),
                          "screen_name": .string("ada"),
                        ]),
                        "work_experience": .array([
                          .object([
                            "company_name": .string("Analytical Engines"),
                            "title": .string("Principal Engineer"),
                            "company_username": .string("engines"),
                            "start_year": .integer(2022),
                            "start_month": .integer(3),
                            "end_year": .integer(2025),
                          ]),
                          .object([
                            "company_name": .string("   "),
                            "title": .string("Ignored empty company"),
                          ]),
                        ]),
                      ])
                    ]),
                  ]),
                ]),
              ])
            ]),
          ])
        ])
      ])
    ])

    let profile = try NormalizationProfile(
      name: "profile-work", version: 1, timelinePath: ["timeline"], indexUnit: .utf16)
    let batch = try await TimelineNormalizer.normalize(
      payload, profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: owner.id, timeline: .user, owner: "42"),
        direction: .refresh, responseRevision: "r1"))
    let userPatch = try #require(batch.entities.users.first)
    #expect(userPatch.verified == .value(true))
    guard case .value(let experience)? = userPatch.workExperience else {
      Issue.record("Expected parsed workExperience")
      return
    }
    #expect(experience.count == 1)
    #expect(experience[0].companyName == "Analytical Engines")
    #expect(experience[0].title == "Principal Engineer")
    #expect(experience[0].companyUsername == "engines")
    #expect(experience[0].dateRangeText == "2022-03 – 2025")
  }

  @Test func shareRoutesResolveToReadOnlyHandoffTargets() throws {
    #expect(
      LinkResolver.resolve(try #require(URL(string: "roost://share/compose"))) == .route(.drafts))
    #expect(
      LinkResolver.resolve(try #require(URL(string: "roost://share/chat"))) == .route(.messages))
    #expect(
      LinkResolver.resolve(try #require(URL(string: "roost://share/chat/conv-1")))
        == .route(.conversation("conv-1")))
    #expect(
      LinkResolver.resolve(try #require(URL(string: "roost://share/chat/compose")))
        == .unsupported)
    #expect(
      LinkResolver.resolve(try #require(URL(string: "roost://share/unknown"))) == .unsupported)
  }
}
