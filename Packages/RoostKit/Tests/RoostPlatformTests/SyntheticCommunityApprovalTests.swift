@testable import RoostLive
@testable import RoostSynthetic

#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostProtocol
  import Testing

  @testable import RoostPlatform

  struct SyntheticCommunityApprovalTests {
    @Test func syntheticApprovalPersistsPerAccountAndNamespaceWithoutBecomingMember() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let otherRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: otherRoot)
      }
      let owner = AccountRef(id: AccountID(userID: "synthetic-one"), sessionGeneration: 1)
      let other = AccountID(userID: "synthetic-two")
      let source: JSONValue = .object([
        "rest_id": .string("600003"), "role": .string("NonMember"),
        "actions": .object([
          "join_action_result": .object([
            "__typename": .string("CommunityJoinActionUnavailable"),
            "reason": .string("ViewerRequestRequired"),
          ])
        ]),
      ])
      let writes = SyntheticWrites(directory: root)
      let changer = SyntheticApprovalCommunityMembership(writes: writes)
      #expect(changer.requestsAvailable)
      try await changer.requestToJoin(answer: "Optional", community: "600003", owner: owner)
      let restarted = SyntheticWrites(directory: root)
      let pending = restarted.apply(to: source, account: owner.id)
      #expect(pending.at(["role"])?.stringValue == "NonMember")
      #expect(
        pending.at(["actions", "join_action_result", "reason"])?.stringValue
          == "ViewerRequestPending")
      #expect(restarted.apply(to: source, account: other) == source)
      #expect(
        SyntheticWrites(directory: otherRoot).apply(to: source, account: owner.id) == source
      )
      await #expect(throws: PublishingError.rejected) {
        try await changer.requestToJoin(answer: "", community: "600003", owner: owner)
      }
      await #expect(throws: PublishingError.unavailable) {
        try await changer.requestToJoin(answer: "", community: "600001", owner: owner)
      }
    }
  }
#endif
