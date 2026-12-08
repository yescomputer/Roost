import Foundation
import RoostIdentity
import Testing

struct TimelineKindTests {
  // Frozen from the string query vocabulary, independent of the enum's case names.
  private static let legacyNames = [
    "home", "post", "user", "bookmarks", "notifications", "lists", "list", "community",
    "communities", "pinned", "pinnable", "topic", "search", "likes", "card", "user-name",
    "user-lookup", "user-lookup-id", "user-posts", "user-directory", "relationship-directory",
    "post-interactions", "edit-history", "hidden-replies", "list-header", "list-members",
    "community-header", "reply-capabilities", "list-followers", "list-suggestions",
    "list-discovery", "user-lists", "community-media", "community-members", "community-search",
    "communities-feed", "communities-explore", "community-discovery", "community-topics",
  ]

  @Test func knownKindsContainFrozenLegacyVocabularyAndReviewedDiscoveryAdditions() {
    let added = ["explore", "explore-segment", "news-story", "connect-people", "custom"]
    #expect(Set(TimelineKind.allCases.map(\.rawValue)) == Set(Self.legacyNames + added))
    #expect(TimelineKind.allCases.count == Self.legacyNames.count + added.count)
  }

  @Test(arguments: legacyNames, [false, true])
  func legacyQueryBytesAndDiagnosticNamesStayUnchanged(name: String, excluded: Bool) throws {
    let exclusions = excluded ? #""excludedTopicIDs":["0009007199254740993","opaque-topic"],"# : ""
    let legacy = Data(
      (#"{"account":{"provider":"x","userID":"00090071992547409931234"},"child":"replies","#
        + exclusions
        + #""filter":"photos","owner":"00092233720368547758070","sort":"ranked","timeline":""#
        + name + #"","topic":"opaque-topic","version":1}"#).utf8)
    let query = try JSONDecoder().decode(QueryIdentity.self, from: legacy)
    #expect(query.timeline.rawValue == name && "\(query.timeline)" == name)
    #expect(query.account.userID == "00090071992547409931234")
    #expect(query.owner == "00092233720368547758070")
    #expect(query.child == "replies" && query.sort == "ranked" && query.filter == "photos")
    #expect(query.topic == "opaque-topic" && query.version == 1)
    #expect(query.excludedTopicIDs == (excluded ? ["0009007199254740993", "opaque-topic"] : []))
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(try encoder.encode(query) == legacy)
  }

  @Test(arguments: [
    #""""#, #""Home""#, #""user_name""#, #""bookmark""#, #""local-profile""#,
    #""future-timeline""#, "null", "1", "true", "{}", "[]",
  ])
  func invalidKindsFailAtTheTimelineField(fragment: String) throws {
    let input = Data(
      (#"{"account":{"provider":"x","userID":"fixture"},"filter":"","sort":"latest","timeline":"#
        + fragment + #", "version":1}"#).utf8)
    do {
      _ = try JSONDecoder().decode(QueryIdentity.self, from: input)
      Issue.record("Invalid timeline kind became a valid query: \(fragment)")
    } catch let error as DecodingError {
      let context: DecodingError.Context
      switch error {
      case .dataCorrupted(let value), .typeMismatch(_, let value), .valueNotFound(_, let value):
        context = value
      case .keyNotFound:
        Issue.record("A present invalid timeline was treated as missing")
        return
      @unknown default:
        Issue.record("Unexpected decoding error")
        return
      }
      #expect(context.codingPath.map(\.stringValue) == ["timeline"])
    }
  }

  @Test func missingKindNeverDefaultsToHome() throws {
    let input = Data(
      #"{"account":{"provider":"x","userID":"fixture"},"filter":"","sort":"latest","version":1}"#
        .utf8)
    do {
      _ = try JSONDecoder().decode(QueryIdentity.self, from: input)
      Issue.record("A missing timeline became a valid query")
    } catch DecodingError.keyNotFound(let key, let context) {
      #expect(key.stringValue == "timeline" && context.codingPath.isEmpty)
    }
  }
}
