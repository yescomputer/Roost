import Foundation
import RoostAppleBridges
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostUI

struct CustomTimelinesModelTests {
  @Test @MainActor func previewSavePinSwitchAccountsAndSyncHomeStrip() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(
      url: root.appendingPathComponent("model.store"))
    let accountA = try await install("2001", store: database)
    let accountB = try await install("2002", store: database)
    let store = CustomTimelineSourceStore(persistence: database)

    let sampleCandidates = try Self.makeCandidates()
    let model = CustomTimelinesModel(
      store: store,
      previewer: StubPreviewer(),
      syntheticCandidates: { _ in sampleCandidates },
      owner: accountA)
    await model.reload(for: accountA)

    let exploreCandidates = try #require(model.syntheticCandidates?(.explore))
    let searchCandidate = try #require(
      exploreCandidates.first { $0.operationName == "SearchTimeline" })
    let lookupCandidate = try #require(
      exploreCandidates.first { $0.operationName == "UserPreferencesLookup" })

    // URT candidate passes preview; non-URT lookup fails preview.
    let preview = try await model.preview(searchCandidate, owner: accountA)
    #expect(preview.postCount == 3)
    await #expect(throws: NormalizationError.missingTimeline) {
      _ = try await model.preview(lookupCandidate, owner: accountA)
    }

    let created = try await model.create(
      from: searchCandidate, title: "Swift Concurrency", pinnedToHome: true, owner: accountA)
    #expect(model.pinnedItems(owner: accountA).map(\.id) == [created.homePinID])
    #expect(model.pinnedItems(owner: accountA).first?.route == .customTimeline(created.id))

    // SceneNavigation accepts the custom pin on Home and clears it when unpinned.
    let navigation = SceneNavigation()
    navigation.bind(accountA)
    navigation.syncPinned(["list-1", created.homePinID])
    navigation.showPinned(created.homePinID)
    #expect(navigation.homePinned == created.homePinID)

    await model.setPinned(id: created.id, pinned: false, owner: accountA)
    #expect(model.pinnedItems(owner: accountA).isEmpty)
    navigation.syncPinned(["list-1"])
    #expect(navigation.homePinned == nil)

    // Switching accounts isolates custom timeline sources across immutable per-account models.
    let modelB = CustomTimelinesModel(
      store: store,
      previewer: StubPreviewer(),
      syntheticCandidates: { _ in sampleCandidates },
      owner: accountB)
    await modelB.reload(for: accountB)
    #expect(modelB.sources(owner: accountB).isEmpty)
    #expect(modelB.sources(owner: accountA).isEmpty)

    let modelA2 = CustomTimelinesModel(
      store: store,
      previewer: StubPreviewer(),
      syntheticCandidates: { _ in sampleCandidates },
      owner: accountA)
    await modelA2.reload(for: accountA)
    #expect(modelA2.sources(owner: accountA).map(\.id) == [created.id])
    await modelA2.delete(id: created.id, owner: accountA)
    #expect(modelA2.sources(owner: accountA).isEmpty)
  }

  private static func makeCandidates() throws -> [SniffedTimelineCandidate] {
    let searchURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticModel01/SearchTimeline?variables=%7B%22rawQuery%22%3A%22swift%22%7D"
      ))
    let lookupURL = try #require(
      URL(
        string:
          "https://x.com/i/api/graphql/OpSyntheticModel02/UserPreferencesLookup?variables=%7B%7D"))
    return [
      try CustomTimelineSourceValidator.parseCandidate(method: "GET", url: searchURL),
      try CustomTimelineSourceValidator.parseCandidate(method: "GET", url: lookupURL),
    ]
  }

  private struct StubPreviewer: CustomTimelinePreviewing {
    func preview(_ candidate: SniffedTimelineCandidate, owner: AccountRef) async throws
      -> SniffedTimelinePreview
    {
      if candidate.operationName == "UserPreferencesLookup" {
        throw NormalizationError.missingTimeline
      }
      return SniffedTimelinePreview(
        postCount: 3, entryCount: 3, hasBottomCursor: true,
        sampleAuthors: ["@roost"], sampleSnippets: ["Sample post"])
    }
  }

  private func install(_ id: String, store: PersistenceActor) async throws -> AccountRef {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: 1)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }
}
