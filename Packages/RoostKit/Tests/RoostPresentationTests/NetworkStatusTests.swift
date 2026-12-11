import Foundation
import Observation
import RoostAppleBridges
import RoostMedia
import RoostPlatform
import Testing

@testable import RoostSynthetic
@testable import RoostUI

private struct ScriptedPaths: NetworkPathObserving {
  let stream: AsyncStream<NetworkPathReading>
  func readings() -> AsyncStream<NetworkPathReading> { stream }
}

struct NetworkStatusTests {
  @MainActor private func waitFor(_ status: NetworkStatus, generation: UInt64) async {
    while status.path.generation < generation { await Task.yield() }
  }

  @MainActor private func countNotifications(
    observing read: () -> Void, during change: () async -> Void
  ) async -> Int {
    let changes = AsyncStream<Void>.makeStream()
    withObservationTracking(read) { changes.continuation.yield(()) }
    await change()
    changes.continuation.finish()
    var count = 0
    for await _ in changes.stream { count += 1 }
    return count
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func everyPathReportAdvancesTheGenerationPagesCompareAgainst() async {
    let (stream, continuation) = AsyncStream<NetworkPathReading>.makeStream()
    let status = NetworkStatus(paths: ScriptedPaths(stream: stream))
    // Nothing is known yet, so nothing waits on the path and media is not held back.
    #expect(status.path == .unknown && status.path.isSatisfied && !status.hasPath)
    #expect(!status.environment.isExpensive && !status.environment.isConstrained)
    #expect(status.environment.isLowPower == ProcessInfo.processInfo.isLowPowerModeEnabled)
    continuation.yield(
      NetworkPathReading(isSatisfied: false, isExpensive: true, isConstrained: true))
    await waitFor(status, generation: 1)
    #expect(status.environment.isExpensive && status.environment.isConstrained)
    continuation.yield(
      NetworkPathReading(isSatisfied: false, isExpensive: false, isConstrained: false))
    await waitFor(status, generation: 2)
    #expect(status.path == NetworkPathState(generation: 2, isSatisfied: false) && status.hasPath)
    #expect(!status.environment.isExpensive && !status.environment.isConstrained)
    // A report with the same properties still counts: it may be another interface or route.
    continuation.yield(
      NetworkPathReading(isSatisfied: false, isExpensive: false, isConstrained: false))
    await waitFor(status, generation: 3)
    continuation.yield(
      NetworkPathReading(isSatisfied: true, isExpensive: true, isConstrained: false))
    await waitFor(status, generation: 4)
    #expect(status.path == NetworkPathState(generation: 4, isSatisfied: true))
    #expect(status.environment.isExpensive && !status.environment.isConstrained)
    continuation.finish()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func unchangedPathReportsDoNotInvalidateEnvironmentOrSatisfactionReaders() async {
    let (stream, continuation) = AsyncStream<NetworkPathReading>.makeStream()
    let status = NetworkStatus(paths: ScriptedPaths(stream: stream))
    let steady = NetworkPathReading(isSatisfied: true, isExpensive: false, isConstrained: false)
    continuation.yield(steady)
    await waitFor(status, generation: 1)

    let narrowNotifications = await countNotifications(
      observing: {
        _ = status.environment
        _ = status.hasPath
        _ = status.isSatisfied
      },
      during: {
        continuation.yield(steady)
        await waitFor(status, generation: 2)
        status.refreshPower()
      })
    #expect(narrowNotifications == 0)
    #expect(status.path == NetworkPathState(generation: 2, isSatisfied: true))

    let pathNotifications = await countNotifications(
      observing: { _ = status.path },
      during: {
        continuation.yield(steady)
        await waitFor(status, generation: 3)
      })
    #expect(pathNotifications == 1)

    let satisfactionNotifications = await countNotifications(
      observing: { _ = status.isSatisfied },
      during: {
        continuation.yield(
          NetworkPathReading(isSatisfied: false, isExpensive: false, isConstrained: false))
        await waitFor(status, generation: 4)
      })
    #expect(satisfactionNotifications == 1)
    #expect(!status.isSatisfied && !status.environment.isConnected)
    continuation.finish()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func theSyntheticDropReturnsOnceAfterTheFirstFailedRead() async {
    let network = SyntheticNetworkDrop(restoresAfter: .milliseconds(20))
    var readings = network.readings().makeAsyncIterator()
    #expect(await readings.next()?.isSatisfied == false)
    #expect(!network.isOnline)
    network.readFailed()
    network.readFailed()
    #expect(await readings.next()?.isSatisfied == true)
    #expect(network.isOnline)
    // A listener that arrives later starts from the restored path.
    var later = network.readings().makeAsyncIterator()
    #expect(await later.next()?.isSatisfied == true)
  }
}
