public import Foundation
public import RoostIdentity

/// What an upload has durably reached, saved after every step the server confirmed so the upload
/// can resume after the process ends (MEDIA-07). It keeps identities and counts only; the bytes
/// stay in the app-owned source copy, and no request, header or credential is recorded.
public struct UploadManifest: Sendable, Equatable, Codable {
  public let task: UUID
  public let owner: AccountRef
  public let purpose: UploadPurpose
  public let mediaType: String
  public let category: String
  public let segmentBytes: Int
  public let totalBytes: Int
  /// SHA-256 of the source copy. A resume against different bytes starts over instead of
  /// appending another file's segments to the same media ID.
  public let sourceSHA256: String
  public let durationMilliseconds: Int?
  public var stage: UploadStage
  /// Set once INIT returned. Without it there is nothing on the server to resume.
  public var mediaID: String?
  /// Segments whose APPEND returned. Any other segment is sent again on resume.
  public var completedSegments: Set<Int>
  /// FINALIZE returned, so a resume never finalizes a second time.
  public var finalized: Bool
  /// Last confirmed FINALIZE / STATUS state. A confirmed success resumes locally, without
  /// requiring STATUS (which is not reviewed for photos). Missing on older saved records.
  public var confirmedProcessingState: ProcessingState?
  public let createdAt: Date
  public var updatedAt: Date

  public init(
    task: UUID, owner: AccountRef, purpose: UploadPurpose, mediaType: String, category: String,
    segmentBytes: Int, totalBytes: Int, sourceSHA256: String, durationMilliseconds: Int? = nil,
    stage: UploadStage = .initializing,
    mediaID: String? = nil, completedSegments: Set<Int> = [], finalized: Bool = false,
    confirmedProcessingState: ProcessingState? = nil,
    createdAt: Date, updatedAt: Date? = nil
  ) {
    self.task = task
    self.owner = owner
    self.purpose = purpose
    self.mediaType = mediaType
    self.category = category
    self.segmentBytes = segmentBytes
    self.totalBytes = totalBytes
    self.sourceSHA256 = sourceSHA256
    self.durationMilliseconds = durationMilliseconds
    self.stage = stage
    self.mediaID = mediaID
    self.completedSegments = completedSegments
    self.finalized = finalized
    self.confirmedProcessingState = confirmedProcessingState
    self.createdAt = createdAt
    self.updatedAt = updatedAt ?? createdAt
  }

  public var segmentCount: Int {
    guard segmentBytes > 0, totalBytes > 0 else { return 0 }
    return (totalBytes - 1) / segmentBytes + 1
  }

  /// Bytes in segment `index`; the last segment holds the remainder.
  public func length(ofSegment index: Int) -> Int {
    guard index >= 0, index < segmentCount else { return 0 }
    return min(segmentBytes, totalBytes - index * segmentBytes)
  }

  public var confirmedBytes: Int {
    completedSegments.reduce(0) { $0 + length(ofSegment: $1) }
  }

  /// Acknowledgment removes only the matching complete result, never a newer or partial task.
  public func confirms(_ result: UploadResult) -> Bool {
    task == result.task && owner == result.owner && purpose == result.purpose
      && mediaID == result.mediaID && !result.mediaID.isEmpty
      && totalBytes == result.byteCount && sourceSHA256 == result.sha256
      && (result.category.map { category == $0 } ?? (category != "card_image"))
      && totalBytes > 0 && segmentBytes > 0 && finalized && confirmedProcessingState == .succeeded
      && completedSegments.count == segmentCount
      && completedSegments.allSatisfy { $0 >= 0 && $0 < segmentCount }
  }

  /// Whether this record can continue `request` over a source of `totalBytes` hashing to
  /// `sourceSHA256`. The owner must be the same session: a media ID from an earlier sign-in is
  /// not carried into a later one.
  public func continues(_ request: UploadRequest, totalBytes: Int, sourceSHA256: String) -> Bool {
    totalBytes > 0 && segmentBytes > 0
      && task == request.task && owner == request.owner && purpose == request.purpose
      && mediaType == request.mediaType && category == request.category
      && durationMilliseconds == request.durationMilliseconds
      && segmentBytes == request.segmentBytes && self.totalBytes == totalBytes
      && self.sourceSHA256 == sourceSHA256 && mediaID?.isEmpty == false
      && completedSegments.allSatisfy { $0 >= 0 && $0 < segmentCount }
      && (!finalized || completedSegments.count == segmentCount)
      && (confirmedProcessingState == nil || finalized)
  }
}

/// Durable upload records, one per task and account. Confirmed-result recovery keeps a success
/// until its consumer acknowledges durable storage; candidate step recovery removes successes
/// immediately. Unrecoverable records and a removed account's records can also be discarded.
public protocol UploadManifestStoring: Sendable {
  func manifest(task: UUID, owner: AccountRef) async throws -> UploadManifest?
  func save(_ manifest: UploadManifest) async throws
  func remove(task: UUID, owner: AccountRef) async throws
  /// Atomically remove only a complete record that confirms this durably consumed result.
  func acknowledge(_ result: UploadResult) async throws
  /// Uploads and unacknowledged successful receipts of `owner`, oldest first.
  func manifests(owner: AccountRef) async throws -> [UploadManifest]
}
