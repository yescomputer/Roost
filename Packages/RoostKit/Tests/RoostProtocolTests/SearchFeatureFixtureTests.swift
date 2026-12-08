import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct SearchFeatureFixtureTests {
  @Test(arguments: [
    "list-search-web", "list-search-missing-synthetic", "list-search-error-synthetic",
    "search-languages-success-synthetic", "search-languages-missing-synthetic",
    "search-languages-error-synthetic",
    "notification-all-web", "notification-all-missing-synthetic",
    "notification-all-error-synthetic",
    "notification-mentions-web", "notification-mentions-missing-synthetic",
    "notification-mentions-error-synthetic",
    "bookmark-search-nonempty-web", "bookmark-search-web", "bookmark-search-missing-synthetic",
    "bookmark-search-error-synthetic",
  ])
  func enabledReadFixturesExecuteTheirProductionParser(_ name: String) async throws {
    try await parseFixture(name)
  }
  @Test func languageCodesAcceptMixedCaseSubtags() throws {
    let data: JSONValue = .object([
      "supported_languages": .object([
        "supported_languages": .array([
          .object(["code": .string("zh-Hans"), "name": .string("Chinese")]),
          .object(["code": .string("pt-BR")]), .object(["code": .string("en")]),
        ])
      ])
    ])
    #expect(try SupportedLanguage.decode(data).map(\.code) == ["zh-Hans", "pt-BR", "en"])
  }
  private func parseFixture(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/SearchLists"))
    let fixture = try JSONValue.parse(Data(contentsOf: url))
    let payload = try #require(fixture.at(["payload"]))
    let data = payload.at(["data"]) ?? payload
    func parse() async throws {
      if name.hasPrefix("search-languages") {
        #expect(try SupportedLanguage.decode(data).count == 2)
      } else {
        let mentions = name.hasPrefix("notification-")
        let bookmarks = name.hasPrefix("bookmark-")
        let query = QueryIdentity(
          account: AccountID(userID: "SYNTHETIC-owner"),
          timeline: mentions ? .notifications : bookmarks ? .bookmarks : .search,
          child: name.hasPrefix("notification-all")
            ? nil : mentions ? "mentions" : bookmarks ? "search" : "list",
          filter: mentions ? "" : "SYNTHETIC")
        let path =
          mentions
          ? ["viewer_v2", "user_results", "result", "notification_timeline", "timeline"]
          : [
            "search_by_raw_query", bookmarks ? "bookmarks_search_timeline" : "search_timeline",
            "timeline",
          ]
        let result = try await TimelineNormalizer.normalize(
          data,
          profile: NormalizationProfile(
            name: "SYNTHETIC", version: 1, timelinePath: path, indexUnit: .unicodeScalar),
          context: NormalizationContext(
            query: query, direction: .refresh, responseRevision: "SYNTHETIC"))
        #expect(!result.patch.instructions.isEmpty)
        if name == "bookmark-search-nonempty-web" { #expect(!result.entities.posts.isEmpty) }
        if name == "list-search-web" {
          #expect(
            result.patch.instructions.contains { instruction in
              if case .add(let entries) = instruction {
                return entries.contains { entry in
                  if case .module(let items) = entry.content {
                    return items.contains { if case .list = $0.content { true } else { false } }
                  }
                  return false
                }
              }
              return false
            })
        }
      }
    }
    if name.hasSuffix("web") || name.hasSuffix("success-synthetic") {
      try await parse()
    } else {
      await #expect(throws: (any Error).self) { try await parse() }
    }
  }
}
