#if DEBUG
  import RoostLive
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostProtocol
  import RoostPlatform
  /// Local UI-test cards are never sent to X.
  public nonisolated struct SyntheticPollCardCreator: ChoiceImagePollCardCreating {
    public init() {}
    public func validateChoiceImageCard(
      labels: [String], durationMinutes: Int, owner: AccountRef
    ) async throws {
      try Task.checkCancellation()
      guard PollCardInput(labels: labels, durationMinutes: durationMinutes).isSupported else {
        throw PublishingError.unavailable
      }
    }
    public func createCard(
      _ input: PollCardInput, owner: AccountRef, onDispatched: @escaping @Sendable () -> Void
    ) async throws -> CreatedPollCard {
      try Task.checkCancellation()
      guard input.isSupported else { throw PublishingError.unavailable }
      try await Task.sleep(for: .milliseconds(100))
      try Task.checkCancellation()
      onDispatched()
      return CreatedPollCard(
        creation: try PollCardCreation.decode(
          .object([
            "status": .string("OK"), "card_uri": .string("card://synthetic-" + UUID().uuidString),
          ]),
          httpStatus: 200), input: input, owner: owner)
    }
  }
#endif
