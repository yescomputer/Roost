import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ExploreFixtureTests {
  @Test(arguments: [
    "explorepage-success-synthetic", "explorepage-missing-synthetic", "explorepage-error-synthetic",
    "generictimelinebyid-success-synthetic", "generictimelinebyid-missing-synthetic",
    "generictimelinebyid-error-synthetic",
    "aitrendbyrestid-success-synthetic", "aitrendbyrestid-missing-synthetic",
    "aitrendbyrestid-error-synthetic",
    "explorelocations-success-synthetic", "explorelocations-missing-synthetic",
    "explorelocations-error-synthetic",
    "connecttabtimeline-success-synthetic", "connecttabtimeline-missing-synthetic",
    "connecttabtimeline-error-synthetic",
    "connecttabtimeline-2-success-synthetic", "connecttabtimeline-2-missing-synthetic",
    "connecttabtimeline-2-error-synthetic",
    "set_explore_settings-success-synthetic", "set_explore_settings-missing-synthetic",
    "set_explore_settings-error-synthetic",
    "trendfeedback-1-success-synthetic", "trendfeedback-1-missing-synthetic",
    "trendfeedback-1-error-synthetic",
    "trendfeedback-2-success-synthetic", "trendfeedback-2-missing-synthetic",
    "trendfeedback-2-error-synthetic",
    "trendfeedback-3-success-synthetic", "trendfeedback-3-missing-synthetic",
    "trendfeedback-3-error-synthetic",
    "trendfeedback-4-success-synthetic", "trendfeedback-4-missing-synthetic",
    "trendfeedback-4-error-synthetic",
    "trendfeedback-5-success-synthetic", "trendfeedback-5-missing-synthetic",
    "trendfeedback-5-error-synthetic",
    "trendfeedback-6-success-synthetic", "trendfeedback-6-missing-synthetic",
    "trendfeedback-6-error-synthetic",
  ])
  func everyExploreProfileLoadsThreeNamedFilesThroughItsProductionDecoder(_ name: String)
    async throws
  {
    let file = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/Explore"))
    let wrapper = try JSONValue.parse(Data(contentsOf: file))
    #expect(wrapper.at(["provenance"]) == .string("synthetic"))
    let payload = try #require(wrapper.at(["payload"]))
    func decode() async throws {
      let data = payload.at(["data"]) ?? payload
      if name.hasPrefix("set_explore_settings") {
        try ExploreSettingsAcknowledgement.decode(
          payload.at(["body"])?.stringValue.map { Data($0.utf8) })
      } else if name.hasPrefix("trendfeedback") {
        try TrendFeedbackAcknowledgement.decode(data)
      } else if name.hasPrefix("explorelocations") {
        let locations = try ExploreLocation.decode(data)
        #expect(locations.count == 1 && locations.first?.id == "SYNTHETIC-place")
      } else if name.hasPrefix("aitrendbyrestid") {
        let story = try ExploreStory.decode(data, id: "SYNTHETIC-story")
        #expect(story.title == "SYNTHETIC story" && story.summary == "SYNTHETIC summary")
        #expect(story.timelines.map(\.label) == ["Top", "Latest"])
      } else if name.hasPrefix("explorepage") {
        let value = try ExploreOverview.decode(data)
        #expect(value.initialID == "SYNTHETIC-first")
        #expect(
          value.segments.map(\.timelineID) == ["SYNTHETIC-timeline-one", "SYNTHETIC-timeline-two"])
        let batch = try await TimelineResponseShape.explorePage.normalize(
          data, profile: profile(["explore_page", "body"]), context: context(.explore))
        #expect(batch.exploreOverview == value)
      } else {
        let connect = name.hasPrefix("connecttabtimeline")
        let batch = try await TimelineResponseShape.exploreTimeline.normalize(
          data,
          profile: profile(
            connect ? ["connect_tab_timeline", "timeline"] : ["timeline", "timeline"]),
          context: context(connect ? .connectPeople : .exploreSegment))
        #expect(batch.patch.query.account.userID == "SYNTHETIC-account")
        let entries = batch.patch.instructions.flatMap { instruction -> [TimelineEntry] in
          if case .add(let entries) = instruction { return entries }
          return []
        }
        #expect(entries.count == (connect ? 1 : 2))
        if connect {
          #expect(entries.first?.moduleTitle == "SYNTHETIC Suggested for you")
          #expect(batch.entities.users.count == 1)
        } else {
          guard case .item(.trend(let trend)) = entries.first?.content else {
            Issue.record("Missing trend")
            return
          }
          #expect(trend.target == .story("SYNTHETIC-story"))
          #expect(entries.last?.content == .item(.unknown(rawType: "TimelineFrame", link: nil)))
        }
      }
    }
    if name.contains("success") {
      try await decode()
    } else {
      do {
        try await decode()
        Issue.record("Malformed/error fixture decoded as success")
      } catch {}
    }
  }
  private func profile(_ path: [String]) throws -> NormalizationProfile {
    try NormalizationProfile(
      name: "SYNTHETIC-explore", version: 1, timelinePath: path, indexUnit: .unicodeScalar)
  }
  private func context(_ kind: TimelineKind) -> NormalizationContext {
    NormalizationContext(
      query: QueryIdentity(account: AccountID(userID: "SYNTHETIC-account"), timeline: kind),
      direction: .refresh, responseRevision: "SYNTHETIC-response")
  }
}
