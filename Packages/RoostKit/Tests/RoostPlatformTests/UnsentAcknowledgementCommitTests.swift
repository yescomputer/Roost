import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPlatform
import Synchronization
import Testing

@testable import RoostPersistence

@MainActor @Suite(.serialized) struct UnsentAcknowledgementCommitTests {
  @Test func ce03AcknowledgementCommitFailureIsUnknownAndNeverReplays() async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let draft = try await s.draft()
    let commits = Mutex(0)
    await s.transport.setAfterWrite {
      // Arm only after CreateTweet answered. The next actual commitPublication invocation
      // installs the CE-03 ACK; later unknown-state persistence is not faulted.
      await s.database.setPublicationCommitBoundary {
        let attempt = commits.withLock {
          $0 += 1
          return $0
        }
        if attempt == 1 { throw CocoaError(.fileWriteOutOfSpace) }
      }
    }
    let publisher = try s.publisher()
    do {
      _ = try await publisher.publish(draft, owner: s.owner)
      Issue.record("A failed CE-03 ACK commit must reach the public caller")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .verifying && failure.dispatched)
    }
    let pending = try #require(try await s.drafts.publication(for: draft.id, owner: s.owner))
    #expect(pending.post == nil)
    #expect(commits.withLock { $0 } == 1)
    #expect(await s.transport.counts().writes == 1)
    let cold = try await s.coldRestart()
    let kept = try #require(try await cold.drafts.drafts(owner: cold.owner).drafts.first)
    do {
      _ = try await cold.publisher().publish(kept, owner: cold.owner)
      Issue.record("Cold recovery cannot replay a post whose ACK was lost")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .publishing)
    }
    #expect(
      try await cold.drafts.publication(for: kept.id, owner: cold.owner)?.attempt == pending.attempt
    )
    #expect(await s.transport.counts().writes == 1)
  }
}
