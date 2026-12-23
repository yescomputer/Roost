import Foundation
import RoostDomain
import RoostText
import Testing

@testable import RoostUI

/// Small things read the same everywhere: a post's "Show more", a poll's footer, a bio's last
/// line, Explore's first section and the app's version.
struct DetailPolishTests {
  private static let metrics = PostBodyTail.Metrics(link: 60, ellipsis: 12, gap: 4)

  @Test func showMoreOnABlankLastLineStartsWhereTheTextDoes() {
    // The cut falls on the blank line between two paragraphs: no glyphs to keep a gap from.
    let blank = PostBodyTail.resolve(
      line: 0...0, glyphs: [], bounds: 0...300, metrics: Self.metrics, rightToLeft: false)
    #expect(blank.link == 0 && blank.cut == nil)
    let rightToLeft = PostBodyTail.resolve(
      line: 300...300, glyphs: [], bounds: 0...300, metrics: Self.metrics, rightToLeft: true)
    #expect(rightToLeft.link == 240)
    // After text, the link keeps its gap from the last glyph.
    let afterText = PostBodyTail.resolve(
      line: 0...100, glyphs: [0...100], bounds: 0...300, metrics: Self.metrics,
      rightToLeft: false)
    #expect(afterText.link == 104)
  }

  @Test func anEndedPollSaysSoInItsFooter() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let choices = [PostPoll.Choice(id: "a", label: "A", votes: 0)]
    let open = PostPoll(id: "p", choices: choices, endsAt: now.addingTimeInterval(60))
    #expect(PostPollView.footerState(open, now: now) == .deadline(now.addingTimeInterval(60)))
    let final = PostPoll(
      id: "p", choices: choices, endsAt: now.addingTimeInterval(-60), countsAreFinal: true)
    #expect(PostPollView.footerState(final, now: now) == .finalResults)
    let ended = PostPoll(id: "p", choices: choices, endsAt: now.addingTimeInterval(-60))
    #expect(PostPollView.footerState(ended, now: now) == .ended)
    #expect(PostPollView.footerState(PostPoll(id: "p", choices: choices), now: now) == .none)
  }

  @Test func aBioDoesNotEndWithABlankLine() {
    #expect(ProfileBio.rendered("Somewhere else.\n\n").text == "Somewhere else.")
    #expect(ProfileBio.rendered("  One\n\nTwo \n").text == "One\n\nTwo")
  }

  @Test func exploresFirstSectionIsNotCalledExplore() {
    let first = ExploreSegment(id: "for-you", label: "Explore", timelineID: "t1")
    let news = ExploreSegment(id: "news", label: "News", timelineID: "t2")
    #expect(ExploreSegmentLabel.shown(first, initialID: "for-you") == "For You")
    #expect(ExploreSegmentLabel.shown(news, initialID: "for-you") == "News")
    // Only the first section stands in for the page; another named Explore keeps its name.
    #expect(ExploreSegmentLabel.shown(first, initialID: "news") == "Explore")
  }

  @MainActor @Test func theVersionReadsAsTheSystemWritesIt() {
    struct NoUpdates: AppUpdateChecking {
      func checkForUpdate(currentVersion: String) async -> AppUpdateCheckOutcome {
        .upToDate(currentVersion: currentVersion)
      }
    }
    let model = AppUpdateModel(checker: NoUpdates(), currentVersion: "v1.2.2", buildNumber: "6")
    #expect(model.versionDescription == "Version 1.2.2 (6)")
    let unbuilt = AppUpdateModel(checker: NoUpdates(), currentVersion: "1.2.2", buildNumber: nil)
    #expect(unbuilt.versionDescription == "Version 1.2.2")
    #expect(model.reportedVersion == "1.2.2 (6)" && unbuilt.reportedVersion == "1.2.2")
  }

  /// The prefilled fields only reach the form while their names match its field ids.
  @Test func aBugReportOpensTheFormWithItsOwnFieldsFilledIn() throws {
    let url = AppUpdateMetadata.bugReportURL(version: "1.2.2 (6)", system: "iOS 26.2, iPhone17,1")
    let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(parts.host == "github.com" && parts.path == "/yescomputer/Roost/issues/new")
    let items = Dictionary(
      uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(
      items == [
        "template": "bug_report.yml", "version": "1.2.2 (6)", "os": "iOS 26.2, iPhone17,1",
      ])
    #if os(macOS)
      var root = URL(filePath: #filePath)
      for _ in 0..<5 { root.deleteLastPathComponent() }
      let form = try String(
        contentsOf: root.appending(path: ".github/ISSUE_TEMPLATE/bug_report.yml"), encoding: .utf8)
      for field in ["version", "os"] { #expect(form.contains("    id: \(field)\n")) }
    #endif
  }

  @Test func listsAndCommunitiesAreRoundedSquares() {
    #expect(EntityHeaderMetrics.iconCorner(size: 40) == ReadingStyle.controlRadius)
    #expect(
      EntityHeaderMetrics.iconCorner(size: EntityHeaderMetrics.iconSize)
        == ReadingStyle.mediaRadius)
  }
}
