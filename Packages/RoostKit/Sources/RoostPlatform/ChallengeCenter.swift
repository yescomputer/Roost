import Foundation
public import Observation
public import RoostCredentials
public import RoostDomain
public import RoostIdentity

/// Mirrors the coordinator's pending verification pages for the scenes that present them.
@MainActor @Observable
public final class ChallengeCenter {
  public private(set) var presentations: [ChallengePresentation] = []
  public let coordinator: ChallengeCoordinator
  @ObservationIgnored private var observation: Task<Void, Never>?

  public init(coordinator: ChallengeCoordinator = ChallengeCoordinator()) {
    self.coordinator = coordinator
    observation = Task { [weak self, coordinator] in
      for await pending in await coordinator.presentations() {
        guard let self else { return }
        self.presentations = pending
      }
    }
  }

  deinit { observation?.cancel() }

  public func presentation(for account: AccountRef) -> ChallengePresentation? {
    presentations.first { $0.account == account }
  }

  public func cancel(_ presentation: ChallengePresentation) {
    Task { [coordinator] in await coordinator.cancel(presentation.id) }
  }

  /// Completes the bridge only after the clearance is saved for the page's own session. A page
  /// whose session was replaced, or whose clearance could not be saved, ends as not completed.
  public func clear(
    _ presentation: ChallengePresentation, cookies: [CookieRecord], service: AccountService
  ) async {
    do {
      try await service.importChallengeCookies(
        cookies, page: presentation.page, owner: presentation.account)
      await coordinator.complete(presentation.id)
    } catch {
      await coordinator.cancel(presentation.id)
    }
  }
}
