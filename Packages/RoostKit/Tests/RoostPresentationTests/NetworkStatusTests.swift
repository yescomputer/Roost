import Foundation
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
