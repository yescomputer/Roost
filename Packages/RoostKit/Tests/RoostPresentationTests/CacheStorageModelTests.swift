import Foundation
import RoostDomain
import RoostLive
import Synchronization
import Testing

@testable import RoostUI

struct CacheStorageModelTests {
  @Test @MainActor func clearingRemeasuresAndReportsAPartialFailure() async {
    let size = Mutex(12_000)
    let succeeds = Mutex(true)
    let model = CacheStorageModel(
      measure: { CacheStorageUsage(pagesBytes: 0, mediaBytes: size.withLock { $0 }) },
      clear: {
        size.withLock { $0 = succeeds.withLock { $0 } ? 0 : 3_000 }
        return succeeds.withLock { $0 }
      })
    #expect(model.bytes == nil)
    await model.refresh()
    #expect(model.bytes == 12_000 && !model.measuring)
    await model.clear()
    #expect(model.bytes == 0 && !model.failed && !model.clearing)
    size.withLock { $0 = 5_000 }
    succeeds.withLock { $0 = false }
    await model.clear()
    #expect(model.failed && model.bytes == 3_000)
    // An unreadable size is unknown, not zero.
    let unreadable = CacheStorageModel(
      measure: { CacheStorageUsage(pagesBytes: 100, mediaBytes: nil) }, clear: { true })
    await unreadable.refresh()
    #expect(unreadable.bytes == nil && !unreadable.measuring)
    #expect(unreadable.usage?.pagesBytes == 100 && unreadable.usage?.mediaBytes == nil)
  }

  @Test func negativeOrOverflowedUsageCannotBecomeAValidOrZeroTotal() {
    #expect(CacheStorageUsage(pagesBytes: -1, mediaBytes: 5).totalBytes == nil)
    #expect(CacheStorageUsage(pagesBytes: Int.max, mediaBytes: 1).totalBytes == nil)
    #expect(CacheStorageUsage(pagesBytes: 0, mediaBytes: 0).totalBytes == 0)
  }

  @Test @MainActor func aMeasurementStartedBeforeClearingCannotRestoreOldUsage() async {
    let held = HeldCacheMeasurement()
    var calls = 0
    let model = CacheStorageModel(
      measure: {
        calls += 1
        if calls == 1 { return await held.measure() }
        return CacheStorageUsage(pagesBytes: 0, mediaBytes: 0)
      }, clear: { true })
    let old = Task { await model.refresh() }
    await held.entered()
    #expect(model.measuring)
    await model.clear()
    #expect(model.bytes == 0 && !model.measuring && !model.clearing)
    await held.release()
    await old.value
    #expect(model.bytes == 0 && calls == 2 && !model.failed)
  }
}

private actor HeldCacheMeasurement {
  private var pending: CheckedContinuation<CacheStorageUsage, Never>?
  private var arrival: CheckedContinuation<Void, Never>?
  func measure() async -> CacheStorageUsage {
    await withCheckedContinuation {
      pending = $0
      arrival?.resume()
      arrival = nil
    }
  }
  func entered() async {
    if pending == nil { await withCheckedContinuation { arrival = $0 } }
  }
  func release() {
    pending?.resume(returning: CacheStorageUsage(pagesBytes: 1000, mediaBytes: 2000))
    pending = nil
  }
}
