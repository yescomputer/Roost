import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct SearchRefreshTests {
  @Test func cursorOnlySearchRefreshKeepsPostsAndBothPagingDirections() async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "search-latest-delta", withExtension: "json", subdirectory: "Fixtures/XGQL-398"
      ))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let query = QueryIdentity(
      account: AccountID(userID: "synthetic"), timeline: .search, child: "live", filter: "SwiftUI")
    let profile = try NormalizationProfile(
      name: "search-delta", version: 1,
      timelinePath: ["search_by_raw_query", "search_timeline", "timeline"],
      indexUnit: .unicodeScalar)
    let initial = try await TimelineNormalizer.normalize(
      #require(fixture.at(["payload", "initial", "data"])), profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "initial"))
    let delta = try await TimelineNormalizer.normalize(
      #require(fixture.at(["payload", "delta", "data"])), profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "delta"))
    // Twenty visible entries include a repost with its separately normalized original.
    #expect(initial.entities.posts.count == 21)
    #expect(delta.entities.posts.isEmpty)
    #expect(delta.patch.instructions.count == 2)
    let before = try TimelineReducer.apply(initial.patch, to: TimelineState(query: query))
    let after = try TimelineReducer.apply(delta.patch, to: before)
    #expect(before.entries.count == after.entries.count)
    let posts: (TimelineState) -> [EntryIdentity] = { state in
      state.entries.compactMap { entry in
        if case .item(.post) = entry.content { entry.id } else { nil }
      }
    }
    #expect(posts(before).count == 20)
    #expect(posts(after) == posts(before))
    for position in [CursorPosition.top, .bottom] {
      guard case .value(let expected) = delta.patch.cursors[position] else {
        Issue.record("The captured delta must explicitly replace both cursors")
        continue
      }
      #expect(after.cursors[position] == expected)
    }
  }
}
