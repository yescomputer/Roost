import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostProtocol

/// Synthetic pages of Following in X's popular order (`RWEB-001.web.2`): ranked posts out of time
/// order, a further page that repeats one of them, and an empty page.
struct FollowingPopularFixtureTests {
  private let query = TimelineQuery.followingPopular(account: AccountID(userID: "synthetic-reader"))
    .cacheKey

  private func page(_ name: String, direction: LoadDirection) async throws -> NormalizedBatch {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-001")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "synthetic")
    #expect(fixture.at(["contractID"])?.stringValue == "RWEB-001")
    return try await TimelineResponseShape.urt.normalize(
      try #require(fixture.at(["payload"])),
      profile: try NormalizationProfile(
        name: "RWEB-001.web.2", version: 2, timelinePath: ["data", "home", "home_timeline_urt"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: query, direction: direction, responseRevision: "fixture-popular"))
  }

  private func posts(_ state: TimelineState) -> [String] {
    state.entries.compactMap {
      if case .item(.post(.present(let id), _)) = $0.content { return id.postID }
      return nil
    }
  }

  @Test func rankedPagesKeepXsOrderAndARepeatedPostKeepsItsPlace() async throws {
    let first = try await page("following-popular-synthetic", direction: .refresh)
    #expect(first.issues.filter { [.missingIdentity, .invalidRoot].contains($0.reason) }.isEmpty)
    #expect(
      first.patch.cursors[.bottom] == .value(TimelineCursor(token: "synthetic-popular-bottom-1")))
    var state = try TimelineReducer.apply(first.patch, to: TimelineState(query: query))
    #expect(posts(state) == ["synthetic-popular-1", "synthetic-popular-2", "synthetic-popular-3"])
    // X put an earlier post first; nothing re-sorts the page by time.
    let created = posts(state).compactMap { id -> Date? in
      guard
        case .value(let date) = first.entities.posts.first(where: { $0.id.postID == id })?
          .createdAt
      else { return nil }
      return date
    }
    #expect(created.count == 3 && created != created.sorted(by: >))

    let older = try await page("following-popular-older-synthetic", direction: .append)
    state = try TimelineReducer.apply(older.patch, to: state)
    #expect(
      posts(state) == [
        "synthetic-popular-1", "synthetic-popular-2", "synthetic-popular-3", "synthetic-popular-4",
        "synthetic-popular-5",
      ])
    #expect(state.cursors[.bottom] == TimelineCursor(token: "synthetic-popular-bottom-2"))

    let empty = try await page("following-popular-empty-synthetic", direction: .append)
    let ended = try TimelineReducer.apply(empty.patch, to: state)
    #expect(posts(ended) == posts(state))
  }
}
