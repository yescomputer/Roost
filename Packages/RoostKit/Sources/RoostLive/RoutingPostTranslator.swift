import Foundation
public import RoostDomain

/// Routes each translation request strictly to its requested provider (built-in X or one
/// user-configured cloud service) without any automatic cross-provider fallback.
public struct RoutingPostTranslator: PostTranslating {
  private let xTranslator: any PostTranslating
  private let cloudTranslator: CloudPostTranslator
  private let configuration: @Sendable () async -> TranslationServiceConfiguration

  public init(
    xTranslator: any PostTranslating,
    cloudTranslator: CloudPostTranslator,
    configuration: @escaping @Sendable () async -> TranslationServiceConfiguration
  ) {
    self.xTranslator = xTranslator
    self.cloudTranslator = cloudTranslator
    self.configuration = configuration
  }

  public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    try await translate(request, forceRefresh: false)
  }

  public func translate(
    _ request: PostTranslationRequest, forceRefresh: Bool
  ) async throws(PostTranslationError) -> Translation {
    if request.providerKey == Translation.xProvider {
      return try await xTranslator.translate(request, forceRefresh: forceRefresh)
    }
    let config = await configuration()
    guard let service = config.service(forProviderKey: request.providerKey),
      service.configurationFingerprint == request.configurationFingerprint
    else {
      throw .unavailable
    }
    return try await cloudTranslator.translatePost(request, service: service)
  }
}
