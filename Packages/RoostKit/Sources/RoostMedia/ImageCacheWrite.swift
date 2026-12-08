import Synchronization

public enum ImageCacheWriteState: Sendable, Equatable {
  case pending, saved, failed, cancelled, skipped
}
/// A decoded image can be shown immediately while its optional persistence settles.
/// The receipt retains no image bytes, request URL, account or underlying error text.
public final class ImageCacheWrite: Sendable {
  private let value = Mutex(ImageCacheWriteState.pending)
  init() {}
  public var state: ImageCacheWriteState { value.withLock { $0 } }
  func complete(_ state: ImageCacheWriteState) { value.withLock { $0 = state } }
}
