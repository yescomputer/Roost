import Foundation
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@MainActor @Suite(.serialized) struct UnsentLeaseBoundaryTests {
  @Test(arguments: ["audience", "revision", "session", "account", "request"])
  func sharedRequestContextRejectsChangedLeaseAtEveryCheckpoint(_ field: String) async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let request = try await s.accounts.beginRequest(owner: s.owner)
    let context = s.accounts.pipelineContext(for: request, bearer: nil)
    let original = request.lease.credential
    let credential = CredentialRef(
      account: AccountRef(
        id: field == "account" ? AccountID(userID: "SYNTHETIC-other") : original.account.id,
        sessionGeneration: original.account.sessionGeneration + (field == "session" ? 1 : 0)),
      audience: field == "audience" ? .xOAuth : original.audience, mode: original.mode,
      revision: original.revision + (field == "revision" ? 1 : 0))
    let forged = RequestLease(
      credential: credential, queryGeneration: request.lease.queryGeneration,
      requestID: field == "request" ? UUID() : request.lease.requestID)
    for checkpoint: PipelineCheckpoint in [
      .beforeEncoding, .beforeAuthentication, .beforeResponseEffects, .beforeDecode, .beforeCommit,
    ] {
      try await context.validate(checkpoint, request.lease)
      await #expect(throws: OwnershipError.self) { try await context.validate(checkpoint, forged) }
    }
    await s.accounts.finishRequest(request)
    #expect(await s.transport.counts().writes == 0)
  }
  @Test(arguments: UnsentKind.allCases, ["revision", "session", "account"])
  func bothLiveListsRejectOldLeaseOrReadAgainUnderTheNewRevision(
    _ kind: UnsentKind, _ change: String
  ) async throws {
    let old = UnsentPost(
      id: "SYNTHETIC-old", kind: kind, content: .text("SYNTHETIC stale"),
      executeAtSeconds: kind == .scheduled ? UnsentTestSystem.seconds : nil,
      state: kind == .scheduled ? .scheduled : nil, authorID: kind == .draft ? "100001" : nil)
    let fresh = UnsentPost(
      id: "SYNTHETIC-new", kind: kind, content: .text("SYNTHETIC fresh"),
      executeAtSeconds: old.executeAtSeconds, state: old.state, authorID: old.authorID)
    let s = try await UnsentTestSystem.make(rows: [kind: [old]])
    defer { s.close() }
    let changed = Mutex(false)
    await s.transport.setAfterRead {
      guard
        !changed.withLock({
          let previous = $0
          $0 = true
          return previous
        })
      else { return }
      if change == "revision" {
        let competing = try await s.accounts.beginRequest(owner: s.owner)
        try await s.accounts.commitCookies(
          [CookieRecord(name: "ct0", value: "SYNTHETIC newer", domain: ".x.com")],
          from: #require(URL(string: "https://x.com/home")), request: competing)
        await s.accounts.finishRequest(competing)
        await s.transport.replace(kind, [fresh])
      } else {
        _ = try await s.loginAgain(userID: change == "account" ? "100002" : "100001")
      }
    }
    if change == "revision" {
      // A Cookie rotation keeps the session: the read is delivered without a repeat.
      #expect(try await s.live.list(kind, owner: s.owner) == [old])
      #expect(await s.transport.counts().reads == 1)
    } else {
      await #expect(throws: (any Error).self) { try await s.live.list(kind, owner: s.owner) }
      #expect(await s.transport.counts().reads == 1)
    }
    #expect(changed.withLock { $0 })
    #expect(await s.transport.counts().writes == 0)
  }
}
