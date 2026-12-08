import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia

/// No upload request can be sent; a post with media is never sent.
struct UnavailableUploadCommands: MediaUploadCommands {
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  {
    throw PublishingError.unavailable
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) async throws {
    throw PublishingError.unavailable
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    throw PublishingError.unavailable
  }
  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    throw PublishingError.unavailable
  }
}

/// No live timeline can be fetched.
struct UnconfiguredTimelineDataSource: TimelineDataSource {
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    throw TimelineReadError.unconfigured
  }
  func validate(_ lease: RequestLease) async throws { throw TimelineReadError.unconfigured }
}
