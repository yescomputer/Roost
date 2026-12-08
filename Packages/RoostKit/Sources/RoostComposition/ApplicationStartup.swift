import Foundation
public import Observation
import RoostApplication
import RoostUI

public enum ApplicationLoadState: Sendable, Equatable {
  case loading, cancelling, cancelled, ready, failed
}

public enum ApplicationLoadStage: Sendable, Equatable {
  case database, accounts, preferences
}

/// All windows share one attempt. A cancelled store operation must finish before a retry
/// can open the same files; cancelling a window's waiter does not cancel the shared attempt.
@MainActor @Observable
final class ApplicationStartup {
  private(set) var state: ApplicationLoadState = .loading
  private(set) var stage: ApplicationLoadStage = .database
  @ObservationIgnored private var task: Task<Void, Never>?

  func advance(to stage: ApplicationLoadStage) {
    guard state == .loading else { return }
    self.stage = stage
  }

  func cancel() {
    guard state == .loading, let task else { return }
    state = .cancelling
    task.cancel()
  }

  func run(retry: Bool = false, operation: @escaping @MainActor () async throws -> Void) async {
    if let task {
      await task.value
      return
    }
    guard state == .loading || (retry && (state == .failed || state == .cancelled)) else { return }
    state = .loading
    stage = .database
    let work = Task { @MainActor [weak self] in
      do {
        try Task.checkCancellation()
        try await operation()
        try Task.checkCancellation()
        self?.state = .ready
      } catch {
        self?.state = Task.isCancelled || error is CancellationError ? .cancelled : .failed
      }
      // Clear inside the attempt, so an older awaiting window cannot clear a newer task.
      self?.task = nil
    }
    task = work
    await work.value
  }
}
