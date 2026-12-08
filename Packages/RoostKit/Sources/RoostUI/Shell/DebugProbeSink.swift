#if DEBUG
  import Darwin
  public import Foundation
  import RoostIdentity

  /// Debug-only immutable runtime observation sink. Injected via `ApplicationConfiguration` and
  /// SwiftUI environment instead of global mutable state, and completely compiled out of Release.
  @MainActor public struct DebugProbeSink {
    public let gallery: (([String: String]) -> Void)?
    public let scroll: (([String: String]) -> Void)?
    public let postImage: ((PostImageProbeRecord) -> Void)?
    public let playbackURL: ((URL) -> URL?)?
    public let viewStackDepth: ((String, Int) -> Void)?
    public let readingTypography: ((Double, Double, Double) -> Void)?

    public init(
      gallery: (([String: String]) -> Void)? = nil,
      scroll: (([String: String]) -> Void)? = nil,
      postImage: ((PostImageProbeRecord) -> Void)? = nil,
      playbackURL: ((URL) -> URL?)? = nil,
      viewStackDepth: ((String, Int) -> Void)? = nil,
      readingTypography: ((Double, Double, Double) -> Void)? = nil
    ) {
      self.gallery = gallery
      self.scroll = scroll
      self.postImage = postImage
      self.playbackURL = playbackURL
      self.viewStackDepth = viewStackDepth
      self.readingTypography = readingTypography
    }

    @inline(never)
    func recordViewStackDepth(_ surface: String) {
      guard let viewStackDepth else { return }
      var marker: UInt64 = 0
      let top = unsafe UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
      let current = withUnsafePointer(to: &marker) { UInt(bitPattern: $0) }
      viewStackDepth(surface, top > current ? Int(top - current) : 0)
    }

    func recordPostImage(
      _ snapshot: PostImageSnapshot, event: String, artifact: PostImageArtifact? = nil
    ) {
      postImage?(
        PostImageProbeRecord(
          postID: snapshot.post.id?.postID, event: event, png: artifact?.png,
          width: artifact?.width, height: artifact?.height))
    }
  }

  public nonisolated struct PostImageProbeRecord {
    public let postID: String?
    public let event: String
    public let png: Data?
    public let width: Int?
    public let height: Int?
  }
#endif
