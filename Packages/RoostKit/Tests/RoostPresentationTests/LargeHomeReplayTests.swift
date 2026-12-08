import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

struct LargeHomeReplayTests {
  private struct Envelope: Decodable { let archive: TimelineArchive }
  @Test(.enabled(if: ProcessInfo.processInfo.environment["ROOST_UX_HOME_SNAPSHOT"] != nil))
  func privateLargeHomeSnapshotIsBoundedBeforeProjectionAndCanBeSavedAgain() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["ROOST_UX_HOME_SNAPSHOT"])
    let original = try JSONDecoder().decode(
      Envelope.self, from: Data(contentsOf: URL(fileURLWithPath: path))
    ).archive
    #expect(original.query.timeline == .home)
    #expect(original.entries.count > TimelineWindow.maximumItems)
    let owner = AccountRef(id: original.query.account, sessionGeneration: 1)
    let store = TimelineStore()
    let page = try await store.bind(slotID: UUID(), query: original.query, account: owner)
    try await store.replay(original, ticket: store.beginReplay(page))
    let snapshot = try await store.snapshot(page)
    #expect(snapshot.state.entries.count == TimelineWindow.maximumItems)
    #expect(snapshot.state.cursors[.bottom] == nil && snapshot.state.fetchedAt == nil)
    let rows = try await TimelineProjector().project(snapshot)
    #expect(rows.count <= TimelineWindow.maximumItems && !rows.isEmpty)
    let saved = try await store.archive(page)
    #expect(try JSONEncoder().encode(saved).count < 8 * 1024 * 1024)
    #expect(saved.posts.count < original.posts.count)
  }
}
