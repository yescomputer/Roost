import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct SearchCaptureTests {
  @Test(arguments: [
    "search-top-web", "search-latest-web", "search-people-web", "search-photos-web",
    "search-videos-web",
    "search-top-roost", "search-latest-roost", "search-people-roost", "search-photos-roost",
    "search-videos-roost", "search-photos-older-roost", "search-videos-older-roost",
    "search-top-older-1-roost", "search-top-older-2-roost",
  ])
  func reviewedSearchFixturesKeepEntitiesAndPagination(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-398")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
    #expect(fixture.at(["contractID"])?.stringValue == "XGQL-398")
    let data = try #require(fixture.at(["payload", "data"]))
    let batch = try await TimelineNormalizer.normalize(
      data,
      profile: NormalizationProfile(
        name: "reviewed-search", version: 1,
        timelinePath: ["search_by_raw_query", "search_timeline", "timeline"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "synthetic"), timeline: .search),
        direction: .refresh, responseRevision: name))
    #expect(!batch.entities.users.isEmpty)
    if name.contains("people") {
      #expect(batch.entities.posts.isEmpty)
      #expect(batch.entities.users.count == 20)
    } else {
      #expect(!batch.entities.posts.isEmpty)
      #expect(
        batch.entities.posts.allSatisfy { if case .value = $0.author { true } else { false } })
    }
    #expect(batch.patch.cursors[.bottom] != nil)
    #expect(!batch.issues.contains { $0.reason == .missingIdentity })
    // Redaction changes text lengths; these fixtures prove structure/identity, not text offsets.
  }
}
