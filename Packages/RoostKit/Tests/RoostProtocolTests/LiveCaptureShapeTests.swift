import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// Runs a response captured from X's web client (kept in the ignored `.build/`, never
/// committed) through a response shape and prints only counts and issue categories. Skipped
/// unless `ROOST_CAPTURE_FILE` names the file; `ROOST_CAPTURE_ROOT` gives the dotted response
/// root (default `data.home.home_timeline_urt`) and `ROOST_CAPTURE_SHAPE` the shape (default
/// `urt`).
struct LiveCaptureShapeTests {
  private static let environment = ProcessInfo.processInfo.environment
  private static let file = environment["ROOST_CAPTURE_FILE"]

  @Test(.enabled(if: file != nil)) func capturedWebResponseNormalizes() async throws {
    let data = try Data(contentsOf: URL(filePath: try #require(Self.file)))
    let value = try JSONDecoder().decode(JSONValue.self, from: data)
    let root = (Self.environment["ROOST_CAPTURE_ROOT"] ?? "data.home.home_timeline_urt")
      .split(separator: ".").map(String.init)
    let shape = try #require(
      TimelineResponseShape(rawValue: Self.environment["ROOST_CAPTURE_SHAPE"] ?? "urt"))
    let profile = try NormalizationProfile(
      name: "web-capture", version: 1, timelinePath: root, indexUnit: .unicodeScalar)
    let result = try await shape.normalize(
      value, profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "capture"), timeline: .home),
        direction: .refresh, responseRevision: "capture"))
    var entries = 0
    for instruction in result.patch.instructions {
      if case .add(let added) = instruction { entries += added.count }
    }
    let withText = result.entities.posts.filter {
      if case .value = $0.content { return true }
      return false
    }.count
    let withAuthor = result.entities.posts.filter {
      if case .value = $0.author { return true }
      return false
    }.count
    let polls = result.entities.posts.compactMap { post -> PostPoll? in
      guard case .value(let card) = post.card else { return nil }
      return card.poll
    }
    print(
      "CAPTURE polls=\(polls.count) final=\(polls.filter { $0.countsAreFinal == true }.count) knownTotals=\(polls.filter { $0.totalVotes != nil }.count)"
    )
    if let text = Self.environment["ROOST_CAPTURE_EXPECT_POLLS"] {
      let expected = try #require(Int(text))
      #expect(polls.count == expected)
    }
    var issues: [String: Int] = [:]
    for issue in result.issues {
      // Paths can contain real entry IDs. Only the category is safe for probe output.
      issues[issue.reason.rawValue, default: 0] += 1
    }
    print("CAPTURE instructions=\(result.patch.instructions.count) entries=\(entries)")
    print(
      "CAPTURE posts=\(result.entities.posts.count) withText=\(withText) withAuthor=\(withAuthor) users=\(result.entities.users.count)"
    )
    print("CAPTURE cursors=\(result.patch.cursors.keys.map { "\($0)" }.sorted())")
    for (key, count) in issues.sorted(by: { $0.key < $1.key }) {
      print("CAPTURE issue \(key) ×\(count)")
    }
    #expect(entries > 0)
    if Self.environment["ROOST_CAPTURE_EXPECT_POSTS"] != "0" {
      #expect(!result.entities.posts.isEmpty)
    }
  }
}
