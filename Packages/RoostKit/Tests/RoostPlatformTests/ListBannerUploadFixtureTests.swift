import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostProtocol
import Testing

@MainActor @Suite(.serialized) struct ListBannerUploadFixtureTests {
  @Test(arguments: [
    "list-banner-init-success-synthetic", "list-banner-finalize-missing-synthetic",
    "list-banner-status-pending-synthetic", "list-banner-init-error-synthetic",
  ])
  func everyEnabledFixtureRunsThroughTheActualBannerUploadDecoder(_ name: String) async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent()
    let file = root.appendingPathComponent(
      "RoostProtocolTests/Fixtures/SearchLists/" + name + ".json")
    let fixture = try JSONValue.parse(Data(contentsOf: file))
    #expect(fixture.at(["provenance"])?.stringValue == "synthetic")
    let payload = try #require(fixture.at(["payload"]))
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let stage = name.contains("init-") ? "INIT" : "FINALIZE"
    await s.transport.reply(stage, status: stage == "INIT" ? 202 : 201, payload: payload)
    let live = try ListBannerServiceTests().source(s)
    let result = await live.changeBanner(
      try ListBannerServiceTests().image(s.base.root), listID: "SYNTHETIC-list", owner: s.base.owner
    )
    let bad = name.contains("missing") || name.contains("error")
    if bad {
      guard case .notSent = result.outcome else {
        Issue.record("Bad fixture reached the final list write")
        return
      }
      #expect(!result.dispatched)
      #expect(await s.transport.writes.contains("EditListBanner") == false)
    } else {
      #expect(result.outcome == .confirmed(.ack))
      #expect(await s.transport.writes.contains("EditListBanner"))
    }
    if name.contains("pending") {
      #expect(
        await s.transport.requests.contains { $0.url?.query?.contains("command=STATUS") == true })
    }
  }
}
