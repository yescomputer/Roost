import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// A reader whose answers the test releases one by one, in any order.
private actor ScriptedLimitsReader: ComposeCapabilitiesReading {
  private var waiting:
    [(owner: AccountRef, reply: CheckedContinuation<ComposeCapabilityInputs, any Error>)] = []
  private(set) var calls = 0

  func read(owner: AccountRef) async throws -> ComposeCapabilityInputs {
    calls += 1
    return try await withCheckedThrowingContinuation { waiting.append((owner, $0)) }
  }

  func pending() -> Int { waiting.count }

  func answer(
    _ index: Int, with config: [String: JSONValue] = [:], claims: ComposeAccountClaims = .none
  ) {
    let call = waiting[index]
    call.reply.resume(
      returning: ComposeCapabilityInputs(
        owner: call.owner, claims: claims, config: ComposeFeatureConfig(values: config)))
  }

  func fail(_ index: Int, with error: any Error) { waiting[index].reply.resume(throwing: error) }
}

/// Always answers for `answerFor`, whoever asked.
private struct WrongOwnerReader: ComposeCapabilitiesReading {
  let answerFor: AccountRef
  func read(owner: AccountRef) async throws -> ComposeCapabilityInputs {
    ComposeCapabilityInputs(
      owner: answerFor, claims: ComposeAccountClaims(claimIDs: ["premium-plus"], resourceIDs: []),
      config: ComposeFeatureConfig(values: [:]))
  }
}

private actor WaitLog {
  private(set) var waits: [Duration] = []
  func append(_ duration: Duration) { waits.append(duration) }
}

private struct ReadFailed: Error {}

/// Reading the posting account's limits: one owner, reuse, spacing, failures that keep the last
/// result, and late answers that are dropped.
@MainActor
struct ComposeCapabilitiesModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-reader"), sessionGeneration: 1)
  private let other = AccountRef(id: AccountID(userID: "fixture-other"), sessionGeneration: 1)

  private final class TestClock {
    var instant = ContinuousClock.now
    var date = Date(timeIntervalSince1970: 4_102_444_800)
  }

  private func model(
    _ reader: ScriptedLimitsReader, owner: AccountRef, clock: TestClock
  ) -> ComposeCapabilitiesModel {
    ComposeCapabilitiesModel(
      source: reader, owner: owner, now: { clock.date }, clock: { clock.instant },
      sleep: { _ in })
  }

  private func waitFor(_ condition: () async -> Bool) async {
    for _ in 0..<2_000 {
      if await condition() { return }
      await Task.yield()
    }
    Issue.record("condition not reached")
  }

  @Test func theFirstOpenReadsAndShowsTheResultWithItsTime() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let limits = model(reader, owner: owner, clock: clock)
    #expect(limits.state == .neverRead && limits.isAvailable)
    limits.open()
    #expect(limits.state == .reading(previous: nil))
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0, with: ["media_async_upload_max_video_duration": .integer(1_200)])
    await waitFor { !limits.state.isReading }
    let record = limits.state.record
    #expect(record?.readAt == clock.date)
    #expect(record?.capabilities.maximumTextLength == 280)
    #expect(record?.capabilities.maximumVideoDuration == .seconds(1_200))
    #expect(!(record?.capabilities.hasExtendedLimits ?? true))
  }

  @Test func reopeningSoonReusesTheResultAndRefreshReadsAgain() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let limits = model(reader, owner: owner, clock: clock)
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0)
    await waitFor { !limits.state.isReading }
    clock.instant += .seconds(60)
    limits.open()
    #expect(!limits.state.isReading)
    #expect(await reader.calls == 1)

    // A refresh reads again, and taps while it runs do not add requests.
    clock.date += 60
    limits.refresh()
    limits.refresh()
    limits.open()
    await waitFor { await reader.pending() == 2 }
    await reader.answer(1)
    await waitFor { !limits.state.isReading }
    #expect(await reader.calls == 2)
    #expect(limits.state.record?.readAt == clock.date)

    // After the reuse interval, opening reads again.
    clock.instant += ComposeCapabilitiesModel.reuseInterval
    limits.open()
    #expect(limits.state.isReading)
    await waitFor { await reader.pending() == 3 }
    await reader.answer(2)
    await waitFor { !limits.state.isReading }
  }

  @Test func readsAreSpacedByTheMinimumInterval() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let log = WaitLog()
    let limits = ComposeCapabilitiesModel(
      source: reader, owner: owner, now: { clock.date }, clock: { clock.instant },
      sleep: { await log.append($0) })
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0)
    await waitFor { !limits.state.isReading }
    clock.instant += .seconds(2)
    limits.refresh()
    await waitFor { await reader.pending() == 2 }
    await reader.answer(1)
    await waitFor { !limits.state.isReading }
    #expect(await log.waits == [.seconds(3)])
  }

  @Test func aFailedRefreshKeepsTheLastTrustedResult() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let limits = model(reader, owner: owner, clock: clock)
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0)
    await waitFor { !limits.state.isReading }
    let trusted = limits.state.record
    #expect(trusted != nil)

    limits.refresh()
    #expect(limits.state == .reading(previous: trusted))
    await waitFor { await reader.pending() == 2 }
    await reader.fail(1, with: ComposeCapabilitiesError.configurationUnrecognized)
    await waitFor { !limits.state.isReading }
    #expect(limits.state == .failed(.configurationUnrecognized, previous: trusted))
    #expect(limits.state.record == trusted)

    // Retrying after a failure reads again and replaces the failure.
    limits.refresh()
    await waitFor { await reader.pending() == 3 }
    await reader.fail(2, with: ReadFailed())
    await waitFor { !limits.state.isReading }
    #expect(limits.state.failure == .request(.transport))
    #expect(limits.state.record == trusted)
  }

  @Test func aFailureBeforeAnyResultHasNothingToKeep() async {
    let reader = ScriptedLimitsReader()
    let limits = model(reader, owner: owner, clock: TestClock())
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.fail(0, with: ComposeCapabilitiesError.claimsUnrecognized)
    await waitFor { !limits.state.isReading }
    #expect(limits.state == .failed(.claimsUnrecognized, previous: nil))
  }

  @Test func aLateAnswerForTheAccountLeftBehindNeverReachesTheNewOne() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let first = model(reader, owner: owner, clock: clock)
    first.open()
    await waitFor { await reader.pending() == 1 }

    // The editor now writes as the other account: its own model, its own read.
    let second = model(reader, owner: other, clock: clock)
    first.invalidate()
    second.open()
    await waitFor { await reader.pending() == 2 }
    await reader.answer(
      1, with: [:],
      claims: ComposeAccountClaims(claimIDs: [], resourceIDs: []))
    await waitFor { !second.state.isReading }
    let secondRecord = second.state.record

    // The first account's answer arrives late, with long-post claims: nobody takes it.
    await reader.answer(
      0, claims: ComposeAccountClaims(claimIDs: ["premium-plus"], resourceIDs: []))
    for _ in 0..<50 { await Task.yield() }
    #expect(first.state == .neverRead && first.isInvalidated && !first.isAvailable)
    #expect(second.state.record == secondRecord)
    #expect(second.state.record?.capabilities.allowsLongPosts == false)
  }

  @Test func anAnswerForAnotherAccountOrAnOlderReadIsDropped() async {
    let limits = ComposeCapabilitiesModel(
      source: WrongOwnerReader(answerFor: other), owner: owner, sleep: { _ in })
    limits.open()
    await waitFor { !limits.state.isReading }
    #expect(limits.state == .failed(.unavailable, previous: nil))
  }

  @Test func withoutAReaderOrOwnerNothingIsOffered() {
    let none = ComposeCapabilitiesModel(source: nil, owner: owner)
    none.open()
    #expect(!none.isAvailable && none.state == .neverRead)
    let ownerless = ComposeCapabilitiesModel(source: ScriptedLimitsReader(), owner: nil)
    ownerless.refresh()
    #expect(!ownerless.isAvailable && ownerless.state == .neverRead)
  }
}
