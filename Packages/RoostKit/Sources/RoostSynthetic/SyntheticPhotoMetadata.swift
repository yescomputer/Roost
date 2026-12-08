#if DEBUG
  import RoostLive
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostPlatform
  public nonisolated struct SyntheticPhotoMetadata: PhotoMetadataWriting {
    public init() {}
    public func setAltText(_ text: String, mediaID: String, owner: AccountRef) async throws {
      guard mediaID.hasPrefix("synthetic-media-"), PhotoAltText.normalized(text) != nil,
        PhotoAltText.remaining(text) >= 0
      else { throw PublishingError.unavailable }
      try await Task.sleep(for: .milliseconds(100))
    }
  }
#endif
