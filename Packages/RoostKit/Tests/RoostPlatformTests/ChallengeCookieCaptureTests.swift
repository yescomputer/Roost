import Foundation
import RoostCredentials
import Testing

@testable import RoostAppleBridges

@MainActor
struct ChallengeCookieCaptureTests {
  @MainActor private final class Fixture {
    var cookies: [CookieRecord] = []
    var delivered: [[CookieRecord]] = []
    var reads = 0
    var waits: [CheckedContinuation<Void, Never>] = []
    var deferredReads: [CheckedContinuation<[CookieRecord], Never>] = []
    var deferRead = false
    lazy var capture = ChallengeCookieCapture(
      page: URL(string: "https://x.com/")!,
      readCookies: { [unowned self] in
        self.reads += 1
        if self.deferRead {
          return await withCheckedContinuation { self.deferredReads.append($0) }
        }
        return self.cookies
      },
      settle: { [unowned self] in
        await withCheckedContinuation { self.waits.append($0) }
      },
      complete: { [unowned self] in self.delivered.append($0) })

    func finishInterval() { waits.removeFirst().resume() }
    func stop() {
      capture.reset()
      for wait in waits { wait.resume() }
      for read in deferredReads { read.resume(returning: []) }
      waits.removeAll()
      deferredReads.removeAll()
    }
  }

  private func clearance(_ value: String, expires: Date? = nil) throws -> CookieRecord {
    try CookieRecord(name: "cf_clearance", value: value, domain: ".x.com", expires: expires)
  }

  private func until(_ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(1))
    }
    try #require(condition())
  }

  @Test func test_NET_18_lateClearanceWaitsForConfirmationAndExcludesOtherCookies() async throws {
    let f = Fixture()
    defer { f.stop() }
    // Cookie events alone do not complete a page that has not finished verification.
    f.capture.cookiesDidChange()
    #expect(f.reads == 0)
    f.capture.begin(allowsEmpty: false)
    try await until { f.reads == 1 }
    #expect(f.waits.isEmpty && f.delivered.isEmpty)

    let valid = try clearance("SYNTHETIC-FINAL")
    f.cookies = [
      valid,
      try CookieRecord(name: "auth_token", value: "SYNTHETIC-AUTH", domain: ".x.com"),
      try CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
      try CookieRecord(name: "cf_clearance", value: "SYNTHETIC-OTHER", domain: ".twitter.com"),
      try clearance("SYNTHETIC-EXPIRED", expires: .distantPast),
      try clearance(""),
    ]
    f.capture.cookiesDidChange()
    try await until { f.waits.count == 1 }
    #expect(f.delivered.isEmpty)
    f.finishInterval()
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [[valid]])
    let reads = f.reads
    f.capture.cookiesDidChange()
    #expect(f.reads == reads)
  }

  @Test func changingClearanceRequiresAnotherStableReadEvenWithoutANotification() async throws {
    let f = Fixture()
    defer { f.stop() }
    f.cookies = [try clearance("SYNTHETIC-FIRST")]
    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 1 }
    let final = try clearance("SYNTHETIC-FINAL")
    f.cookies = [final]
    f.finishInterval()
    try await until { f.waits.count == 1 }
    #expect(f.delivered.isEmpty)
    f.finishInterval()
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [[final]])
  }

  @Test func unrelatedCookiesDoNotRestartTheQuietInterval() async throws {
    let f = Fixture()
    defer { f.stop() }
    let valid = try clearance("SYNTHETIC-FINAL")
    f.cookies = [valid]
    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 1 }
    f.cookies.append(try CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"))
    f.capture.cookiesDidChange()
    try await until { f.reads == 2 }
    #expect(f.waits.count == 1)
    f.finishInterval()
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [[valid]])
  }

  @Test func disappearedClearanceWaitsForAnotherCookieEvent() async throws {
    let f = Fixture()
    defer { f.stop() }
    f.cookies = [try clearance("SYNTHETIC-FIRST")]
    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 1 }
    f.cookies = []
    f.finishInterval()
    try await until { f.reads == 2 }
    #expect(f.delivered.isEmpty && f.waits.isEmpty)
    let final = try clearance("SYNTHETIC-FINAL")
    f.cookies = [final]
    f.capture.cookiesDidChange()
    try await until { f.waits.count == 1 }
    f.finishInterval()
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [[final]])
  }

  @Test func retryAndDismissalDiscardPendingCompletion() async throws {
    let f = Fixture()
    defer { f.stop() }
    f.cookies = [try clearance("SYNTHETIC-OLD")]
    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 1 }
    f.capture.reset()
    // A retry cannot finish until its own accepted document has loaded.
    f.capture.cookiesDidChange()
    let final = try clearance("SYNTHETIC-NEW")
    f.cookies = [final]
    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 2 }
    f.finishInterval()
    #expect(f.delivered.isEmpty)
    f.finishInterval()
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [[final]])

    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 1 }
    f.capture.reset()
    f.finishInterval()
    await Task.yield()
    #expect(f.delivered.count == 1)
  }

  @Test func navigationInvalidatesAnInFlightCookieRead() async throws {
    let f = Fixture()
    defer { f.stop() }
    f.deferRead = true
    f.capture.begin(allowsEmpty: false)
    try await until { f.deferredReads.count == 1 }
    f.capture.reset()
    f.deferredReads.removeFirst().resume(returning: [try clearance("SYNTHETIC-OLD")])
    await Task.yield()
    #expect(f.delivered.isEmpty && f.waits.isEmpty)
    f.deferRead = false
    f.cookies = [try clearance("SYNTHETIC-NEW")]
    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 1 }
    f.finishInterval()
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [f.cookies])
  }

  @Test func confirmedAccountHomeMayCompleteWithoutAClearanceCookie() async throws {
    let f = Fixture()
    defer { f.stop() }
    f.capture.begin(allowsEmpty: true)
    try await until { f.waits.count == 1 }
    f.finishInterval()
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [[]])
  }

  @Test func unrelatedCookieEventDuringFinalizingReadDoesNotCancelCompletion() async throws {
    let f = Fixture()
    defer { f.stop() }
    let valid = try clearance("SYNTHETIC-FINAL")
    f.cookies = [valid]
    f.capture.begin(allowsEmpty: false)
    try await until { f.waits.count == 1 }

    // Hold the finalizing read open and fire an unrelated cookie notification mid-flight.
    f.deferRead = true
    f.finishInterval()
    try await until { f.deferredReads.count == 1 }
    f.capture.cookiesDidChange()
    #expect(f.deferredReads.count == 1)
    f.deferredReads.removeFirst().resume(returning: [valid])
    try await until { f.delivered.count == 1 }
    #expect(f.delivered == [[valid]])
  }
}
