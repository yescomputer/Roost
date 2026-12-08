import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@testable import RoostSynthetic

@MainActor @Suite(.serialized) struct NotificationFilterSyntheticSceneTests {
  @Test func expirySceneActuallyProvidesAllFourDistinctServerDisplayStates() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let source = SyntheticNotificationFilters(service: s.base.accounts, mode: "expiry")
    let words = try await source.read(owner: s.base.owner, fresh: true).value
    #expect(words.count == 4)
    let permanent = try #require(words.first { $0.id == "SYNTHETIC-permanent" })
    #expect(permanent.expiryKnown && permanent.validUntil == nil)
    let future = try #require(words.first { $0.id == "SYNTHETIC-future" })
    #expect(future.expiryKnown && future.validUntil == 4_086_590_400_000)
    let expired = try #require(words.first { $0.id == "SYNTHETIC-expired" })
    #expect(expired.expiryKnown && expired.validUntil == 962_452_800_000)
    let unknown = try #require(words.first { $0.id == "SYNTHETIC-unknown-expiry" })
    #expect(!unknown.expiryKnown && unknown.validUntil == nil && !unknown.writable)
    #expect(await s.transport.requests.isEmpty)
  }
}
