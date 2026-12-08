import RoostDomain
import RoostIdentity
import RoostLive
import RoostPlatform

/// Deliberately exposes only the explicitly listed capabilities, even when its base implements more.
struct PublishingPostDecorator: PostCreating {
  let base: any PostCreating
  let capabilities: PostCreationCapabilities

  init(base: any PostCreating, capabilities: PostCreationCapabilities = [.standard]) {
    self.base = base
    self.capabilities = capabilities
  }

  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    try await base.validate(validation, owner: owner)
  }

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard supports(request) else { throw PublishingError.unavailable }
    return try await base.create(
      request, owner: owner, beforeSend: beforeSend, onDispatched: onDispatched)
  }

  func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext {
    try await base.readCommunity(id, owner: owner)
  }

  private func supports(_ request: PostCreation) -> Bool {
    switch request {
    case .standard: capabilities.contains(.standard)
    case .threadItem: capabilities.contains(.threadItem)
    case .poll: capabilities.contains(.poll)
    case .choiceImagePoll: capabilities.contains(.choiceImagePoll)
    case .mixedMedia: capabilities.contains(.mixedMedia)
    case .mixedMediaThreadItem: capabilities.contains(.mixedMediaThreadItem)
    case .community: capabilities.contains(.community)
    case .communityMedia: capabilities.contains(.communityMedia)
    case .intent: capabilities.contains(.intent)
    }
  }
}

/// Image-card validation must be explicitly registered alongside this ordinary-card wrapper.
struct PublishingCardDecorator: PollCardCreating {
  let base: any PollCardCreating
  func createCard(
    _ input: PollCardInput, owner: AccountRef, onDispatched: @escaping @Sendable () -> Void
  ) async throws -> CreatedPollCard {
    try await base.createCard(input, owner: owner, onDispatched: onDispatched)
  }
}
