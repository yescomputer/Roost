public import Foundation
public import RoostDomain
public import RoostMedia

/// A modal editor captures one attachment version. Its result is accepted only while this
/// request and account session still own the composer.
public struct ComposerMediaEditRequest: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let attachment: DraftAttachment
  public let file: URL
}

public enum ComposerMediaEditSource: Sendable, Equatable {
  case photo(PhotoEditSource)
  case video(VideoEditSource)
}
