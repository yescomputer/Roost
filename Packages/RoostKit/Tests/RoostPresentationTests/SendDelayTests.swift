import Foundation
import RoostDomain
import RoostIdentity
import RoostTestSupport
import Testing

@testable import RoostUI

@Suite(.timeLimit(.minutes(1))) @MainActor struct SendDelayTests {
  let owner = AccountRef(id: AccountID(userID: "delayed-a"), sessionGeneration: 1)
  @Test func waitStartsAfterSavingAndImmediateSendConsumesOnlyOnce() async throws {
    let saved = TestSuspension()
    let clock = TestSuspension()
    let model = SendDelayController(owner: owner, sleep: { _ in try await clock.wait() })
    model.setActive(true)
    var writes = 0
    model.start(
      owner: owner, delay: .five,
      prepare: {
        try? await saved.wait()
        return !Task.isCancelled
      }, valid: { true },
      send: { writes += 1 })
    #expect(model.phase == .saving && writes == 0)
    model.sendNow()
    #expect(writes == 0)
    saved.release()
    try await waitForObservation { model.isWaiting }
    #expect(writes == 0)
    model.sendNow()
    model.sendNow()
    try await waitForObservation { model.phase == .idle }
    clock.release()
    #expect(writes == 1)
  }
  @Test func backgroundPausesAndForegroundDoesNotAutomaticallyResume() async throws {
    let clock = TestSuspension()
    let model = SendDelayController(owner: owner, sleep: { _ in try await clock.wait() })
    model.setActive(true)
    var writes = 0
    model.start(
      owner: owner, delay: .ten, prepare: { true }, valid: { true }, send: { writes += 1 })
    try await waitForObservation { model.isWaiting }
    model.setActive(false)
    #expect(model.phase == .paused)
    model.sendNow()
    clock.release()
    model.setActive(true)
    #expect(model.phase == .paused && writes == 0)
    model.sendNow()
    try await waitForObservation { model.phase == .idle }
    #expect(writes == 1)
  }
  @Test func cancelSessionReplacementAndChangedIntentCannotSend() async throws {
    let model = SendDelayController(
      owner: owner, sleep: { _ in try await TestSuspension().wait() })
    model.setActive(true)
    var valid = true
    var writes = 0
    func start() {
      model.start(
        owner: owner, delay: .thirty, prepare: { true }, valid: { valid }, send: { writes += 1 })
    }
    start()
    try await waitForObservation { model.isWaiting }
    valid = false
    model.sendNow()
    #expect(model.changed && writes == 0)
    valid = true
    start()
    try await waitForObservation { model.isWaiting }
    model.cancel()
    model.sendNow()
    #expect(writes == 0)
    start()
    try await waitForObservation { model.isWaiting }
    model.cancel()
    model.setActive(false)
    model.sendNow()
    #expect(model.phase == .idle && writes == 0)
    let replacement = SendDelayController(
      owner: AccountRef(id: owner.id, sessionGeneration: 2),
      sleep: { _ in try await TestSuspension().wait() })
    replacement.setActive(true)
    #expect(!replacement.owns(owner))
  }
  @Test func timerExpirationSendsOnceAndFailedSaveNeverArmsTimer() async throws {
    let clock = TestSuspension()
    let model = SendDelayController(owner: owner, sleep: { _ in try await clock.wait() })
    model.setActive(true)
    var writes = 0
    model.start(
      owner: owner, delay: .five, prepare: { false }, valid: { true }, send: { writes += 1 })
    try await waitForObservation { model.phase == .idle }
    #expect(writes == 0)
    model.start(
      owner: owner, delay: .five, prepare: { true }, valid: { true }, send: { writes += 1 })
    try await waitForObservation { model.isWaiting }
    clock.release()
    try await waitForObservation { model.phase == .idle }
    #expect(writes == 1)
    #expect(PreferenceKey.postSendDelay.defaultValue == "0")
    #expect(PreferenceGroup.portableKeys.contains(.postSendDelay))
  }
}
