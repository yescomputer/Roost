#if DEBUG
  import Foundation
  import RoostContracts
  public import RoostDomain
  import RoostIdentity
  import RoostNetworking
  import RoostProtocol
  import Synchronization
  import RoostPlatform
  /// Local UI-test translations: a fixed text for the requested post, bound to the revision the
  /// page sent, so the translation display runs without contacting X.
  public nonisolated struct SyntheticPostTranslator: PostTranslating {
    public init() {}

    public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> Translation
    {
      Translation(
        sourceRevision: request.textRevision,
        text: "Synthetic translation of post \(request.post.postID) (\(request.target)).",
        detectedSource: nil, provider: Translation.xProvider)
    }
  }
#endif
