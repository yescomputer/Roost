public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

public enum DraftPublicationError: Error, Sendable, Equatable {
  /// A persisted attempt may have reached X. Only explicit person-checked acknowledgement
  /// permits another attempt, even if the draft was edited or the process restarted.
  case uncertain
  /// Local cleanup requires a durable remote confirmation, never just an attempted request.
  case unconfirmed
}

public enum DraftMediaVerification: String, Sendable, Codable, Equatable {
  case pending, confirmed
}

public enum DraftCommunityVerification: String, Sendable, Codable, Equatable {
  case pending, confirmed
}

/// The publication attempt is stored in the draft's payload before CreateTweet is sent. A
/// confirmed identity survives local cleanup failure and cannot be erased by ordinary editing.
public struct DraftPublicationReceipt: Sendable, Codable, Equatable {
  public let attempt: UUID
  public let owner: AccountRef
  public let draftID: UUID
  public let revision: UUID
  public let fingerprint: String
  /// The creation options the attempt was granted for. Nil on earlier receipts.
  public let options: DraftPostOptions?
  public let post: PostIdentity?
  /// Mixed media needs an independent identity/order/ALT check after its create ACK.
  /// Nil preserves the existing ordinary-post journal semantics and encoding.
  public let mediaVerification: DraftMediaVerification?
  /// A community ACK retains its target until a fresh focal detail confirms membership of
  /// the post, author and complete saved intent. Community media uses this same journal,
  /// with a strict media check, rather than an independent-post confirmation.
  public let communityVerification: DraftCommunityVerification?
  public var verificationPending: Bool {
    mediaVerification == .pending || communityVerification == .pending
  }

  public init(
    attempt: UUID, owner: AccountRef, draftID: UUID, revision: UUID, fingerprint: String,
    post: PostIdentity? = nil, mediaVerification: DraftMediaVerification? = nil,
    communityVerification: DraftCommunityVerification? = nil,
    options: DraftPostOptions? = nil
  ) {
    self.attempt = attempt
    self.owner = owner
    self.draftID = draftID
    self.revision = revision
    self.fingerprint = fingerprint
    self.options = options
    self.post = post
    self.mediaVerification = mediaVerification
    self.communityVerification = communityVerification
  }

  func matchesAttempt(_ other: Self) -> Bool {
    attempt == other.attempt && owner == other.owner && draftID == other.draftID
      && revision == other.revision && fingerprint == other.fingerprint
      && options == other.options
      && (mediaVerification != nil) == (other.mediaVerification != nil)
      && (communityVerification != nil) == (other.communityVerification != nil)
  }
}

extension DraftStore {
  public func publication(for id: UUID, owner: AccountRef) async throws
    -> DraftPublicationReceipt?
  {
    try await persistence.draftPublication(for: id, owner: owner)
  }

  package func publications(for ids: Set<UUID>, owner: AccountRef) async throws
    -> [UUID: DraftPublicationReceipt]
  {
    try await persistence.draftPublications(for: ids, owner: owner)
  }

  /// A new receipt grants one caller permission to create. An existing pending receipt always
  /// throws; an existing confirmed receipt resolves the old attempt without another request.
  public func beginPublication(
    _ draft: Draft, owner: AccountRef, requiresMediaVerification: Bool = false,
    requiresCommunityVerification: Bool = false, unsentAttempt: UUID? = nil
  ) async throws
    -> DraftPublicationReceipt
  {
    try await persistence.beginDraftPublication(
      draft, owner: owner, requiresMediaVerification: requiresMediaVerification,
      requiresCommunityVerification: requiresCommunityVerification, unsentAttempt: unsentAttempt)
  }

  public func confirmPublication(
    _ receipt: DraftPublicationReceipt, post: PostIdentity, owner: AccountRef
  ) async throws {
    try await persistence.confirmDraftPublication(receipt, post: post, owner: owner)
    try await notifyPublicationAcknowledged(receipt, post: post)
  }

  /// Call only after the person explicitly checked that this uncertain attempt was not sent.
  public func acknowledgeUncertainPublication(_ id: UUID, attempt: UUID, owner: AccountRef)
    async throws -> Draft
  {
    try await persistence.acknowledgeDraftPublication(id, attempt: attempt, owner: owner)
  }

  @discardableResult
  public func completePublication(_ receipt: DraftPublicationReceipt, owner: AccountRef)
    async throws -> [DraftAttachment]
  {
    let removed = try await persistence.completeDraftPublication(receipt, owner: owner)
    try await notifyPublicationCompleted(receipt)
    return removed
  }

  /// The caller has checked a fresh detail against a standalone saved intent. Linked items
  /// confirm through ThreadDraftStore, atomically with their prefix advancement.
  public func confirmMediaVerification(_ receipt: DraftPublicationReceipt, owner: AccountRef)
    async throws
  {
    try await persistence.confirmDraftMediaVerification(receipt, owner: owner)
  }

  public func confirmCommunityVerification(_ receipt: DraftPublicationReceipt, owner: AccountRef)
    async throws
  {
    try await persistence.confirmDraftCommunityVerification(receipt, owner: owner)
  }

  public func preparedPollCard(for id: UUID, owner: AccountRef) async throws -> PreparedPollCard? {
    try await persistence.draftPreparedPollCard(for: id, owner: owner)
  }

  public func savePreparedPollCard(
    _ card: PreparedPollCard?, for id: UUID, owner: AccountRef
  ) async throws {
    try await persistence.saveDraftPreparedPollCard(card, for: id, owner: owner)
  }
}

extension DraftPayload {
  /// Sorted JSON includes target, text, attachments and poll intent. An absent poll is omitted
  /// so pre-poll journals keep their original fingerprints. Timestamps/receipts are excluded.
  func publicationFingerprint() throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let canonical = DraftPayload(
      target: target, text: text, attachments: attachments, poll: poll, threadID: threadID,
      options: effectiveOptions.isDefault ? nil : effectiveOptions, videoSource: videoSource)
    let bytes = try encoder.encode(canonical)
    return bytes.sha256Hex
  }
}

extension PersistenceActor {
  /// Every reader and mutation shares this validation, including attachment cleanup. A corrupt
  /// journal must not be mistaken for a draft that is safe to send again.
  func draftPayload(_ row: DraftRecord) throws -> DraftPayload {
    guard !row.isThreadManifest else { throw PersistenceError.corruptRecord }
    let body = try JSONDecoder().decode(DraftPayload.self, from: row.payload)
    guard body.threadID != row.draftID, body.threadID == nil || body.poll == nil else {
      throw PersistenceError.corruptRecord
    }
    guard body.target.communityDestination == nil || body.effectiveOptions.isDefault,
      body.target.communityDestination == nil || !body.hasWarnings,
      body.poll == nil || body.effectiveOptions.isDefault
    else { throw PersistenceError.corruptRecord }
    try body.validatePollIdentity()
    if let unsent = body.unsent {
      guard unsent.draftID == row.draftID, unsent.owner.id.storageKey == row.accountKey,
        body.threadID == nil
      else {
        throw PersistenceError.corruptRecord
      }
    }
    if let receipt = body.publication {
      guard receipt.draftID == row.draftID,
        receipt.owner.id.storageKey == row.accountKey, receipt.fingerprint.count == 64,
        receipt.fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        receipt.post.map({ !$0.postID.isEmpty }) ?? true
      else { throw PersistenceError.corruptRecord }
      let photoVideo = PostMediaComposition.classify(body.attachments) == .photoVideo
      // Tagged photos, a GIF and a source video confirm from a fresh detail as well. They are
      // a new post with one creation intent and no count-based topology.
      let intentScope =
        body.threadID == nil && body.target == .newPost && body.mediaIntent != .plain
      if receipt.mediaVerification != nil {
        let target =
          body.threadID == nil
          ? Self.mixedMediaTarget(body.target) : Self.threadMediaTarget(body.target)
        guard body.poll == nil, target, photoVideo || intentScope,
          receipt.communityVerification == nil,
          receipt.mediaVerification != .confirmed || receipt.post != nil
        else { throw PersistenceError.corruptRecord }
      }
      if let verification = receipt.communityVerification {
        guard body.target.communityDestination != nil,
          receipt.mediaVerification == nil, body.threadID == nil,
          body.attachments.isEmpty
            || (photoVideo && body.attachments.allSatisfy({ $0.upload != nil })),
          verification != .confirmed || receipt.post != nil,
          receipt.revision == row.revision,
          try body.publicationFingerprint() == receipt.fingerprint
        else { throw PersistenceError.corruptRecord }
      }
      if body.target.communityDestination != nil, receipt.communityVerification == nil {
        throw PersistenceError.corruptRecord
      }
      if receipt.mediaVerification == .pending {
        guard photoVideo || intentScope,
          receipt.revision == row.revision,
          try body.publicationFingerprint() == receipt.fingerprint
        else { throw PersistenceError.corruptRecord }
      }
      if body.threadID != nil {
        guard receipt.revision == row.revision,
          try body.publicationFingerprint() == receipt.fingerprint
        else { throw PersistenceError.corruptRecord }
        // A linked photo-and-video item confirms its whole prefix; even a confirmed receipt
        // cannot become an ordinary linked child.
        guard !photoVideo || receipt.mediaVerification != nil else {
          throw PersistenceError.corruptRecord
        }
      }
    }
    return body
  }

  private static func mixedMediaTarget(_ target: DraftTarget) -> Bool {
    switch target {
    case .newPost: true
    case .reply(let post), .quote(let post): !post.postID.isEmpty
    case .community: false
    }
  }

  private static func threadMediaTarget(_ target: DraftTarget) -> Bool {
    switch target {
    case .newPost: true
    case .reply(let post): !post.postID.isEmpty
    case .quote, .community: false
    }
  }

  private func publicationRow(_ id: UUID, owner: AccountRef) throws -> DraftRecord {
    guard let row = try draftRow(id) else { throw DraftError.notFound }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    return row
  }

  func commitPublication() throws {
    do {
      try Task.checkCancellation()
      try checkPublicationCommitBoundary()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func draftPublication(for id: UUID, owner: AccountRef) throws -> DraftPublicationReceipt? {
    try validateDraftOwner(owner)
    guard let row = try draftRow(id) else { return nil }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    return try draftPayload(row).publication
  }

  func draftPublications(for ids: Set<UUID>, owner: AccountRef) throws
    -> [UUID: DraftPublicationReceipt]
  {
    try validateDraftOwner(owner)
    guard !ids.isEmpty else { return [:] }
    let key = owner.id.storageKey
    if ids.count == 1, let id = ids.first {
      guard let row = try draftRow(id) else { return [:] }
      guard row.accountKey == key else { throw DraftError.wrongOwner }
      guard let receipt = try draftPayload(row).publication else { return [:] }
      return [id: receipt]
    }
    let rows: [DraftRecord]
    if ids.count <= 64 {
      let requested = Array(ids)
      rows = try modelContext.fetch(
        FetchDescriptor<DraftRecord>(predicate: #Predicate { requested.contains($0.draftID) }))
    } else {
      rows = try modelContext.fetch(
        FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
    }
    var receipts: [UUID: DraftPublicationReceipt] = [:]
    var found: Set<UUID> = []
    if ids.count > 64 { found.reserveCapacity(ids.count) }
    for row in rows where ids.contains(row.draftID) {
      guard row.accountKey == key else { throw DraftError.wrongOwner }
      if ids.count > 64 { found.insert(row.draftID) }
      if let receipt = try draftPayload(row).publication {
        receipts[row.draftID] = receipt
      }
    }
    if ids.count > 64, found.count < ids.count {
      let missing = Array(ids.subtracting(found))
      var index = 0
      while index < missing.count {
        let end = min(index + 64, missing.count)
        let chunk = Array(missing[index..<end])
        let foreign = try modelContext.fetch(
          FetchDescriptor<DraftRecord>(predicate: #Predicate { chunk.contains($0.draftID) }))
        if foreign.contains(where: { $0.accountKey != key }) {
          throw DraftError.wrongOwner
        }
        index = end
      }
    }
    return receipts
  }

  func draftPreparedPollCard(for id: UUID, owner: AccountRef) throws -> PreparedPollCard? {
    try validateDraftOwner(owner)
    guard let row = try draftRow(id) else { return nil }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    return try draftPayload(row).preparedPollCard
  }

  func saveDraftPreparedPollCard(_ card: PreparedPollCard?, for id: UUID, owner: AccountRef) throws
  {
    try validateDraftOwner(owner)
    let row = try publicationRow(id, owner: owner)
    var body = try draftPayload(row)
    if let card {
      guard let poll = body.poll else { throw DraftError.changed }
      let currentInput = PollCardInput(
        labels: poll.choices.map(\.label), durationMinutes: poll.durationMinutes,
        choiceImageMediaIDs: poll.choices.compactMap { $0.image?.upload?.mediaID })
      guard card.matches(currentInput, owner: owner) else { throw DraftError.changed }
    }
    body.preparedPollCard = card
    row.payload = try JSONEncoder().encode(body)
    try commitPublication()
  }

  func beginDraftPublication(
    _ draft: Draft, owner: AccountRef, threadRun: ThreadRunGrant? = nil,
    requiresMediaVerification: Bool = false, requiresCommunityVerification: Bool = false,
    unsentAttempt: UUID? = nil
  ) throws
    -> DraftPublicationReceipt
  {
    try validateDraftOwner(owner)
    guard draft.owner == owner.id else { throw DraftError.wrongOwner }
    let row = try publicationRow(draft.id, owner: owner)
    var body = try draftPayload(row)
    if let source = body.unsent {
      if source.phase == .ready && !source.auxiliary {
        body.unsent = nil
      } else {
        guard source.id == unsentAttempt, case .publishDraft = source.operation,
          source.publishedPost == nil, !source.content.hasMedia,
          source.content.thread?.isEmpty == true,
          source.content.text == body.text
        else { throw DraftPublicationError.uncertain }
      }
    }
    if let group = body.threadID {
      guard let threadRun, threadRun.groupID == group, draft.threadID == group else {
        throw ThreadDraftError.linkedItem
      }
      try validateThreadItem(draft.id, grant: threadRun, owner: owner)
      let current = try readThread(group, owner: owner)
      guard body.target == (current.confirmed.last.map { .reply($0.post) } ?? .newPost) else {
        throw DraftError.changed
      }
    } else if threadRun != nil || draft.threadID != nil {
      throw ThreadDraftError.linkedItem
    }
    let fingerprint = try DraftPayload(
      target: draft.target, text: draft.text, attachments: draft.attachments, poll: draft.poll,
      threadID: draft.threadID, options: draft.options, videoSource: draft.videoSource
    ).publicationFingerprint()
    guard row.revision == draft.revision, try body.publicationFingerprint() == fingerprint else {
      throw DraftError.changed
    }
    if let receipt = body.publication {
      guard receipt.post != nil else { throw DraftPublicationError.uncertain }
      return receipt
    }
    guard
      body.threadID == nil
        || (PostMediaComposition.classify(body.attachments) == .photoVideo)
          == requiresMediaVerification
    else { throw DraftPublicationError.unconfirmed }
    if requiresMediaVerification {
      let allowedTarget =
        body.threadID == nil
        ? Self.mixedMediaTarget(body.target) : Self.threadMediaTarget(body.target)
      // Tagged photos, a GIF and a source video confirm from a fresh detail as well. They are
      // a new post with one creation intent and no count-based topology.
      let intentScope =
        body.threadID == nil && body.target == .newPost && body.mediaIntent != .plain
      guard body.poll == nil,
        allowedTarget,
        PostMediaComposition.classify(body.attachments) == .photoVideo || intentScope,
        body.attachments.allSatisfy({ $0.upload != nil })
          || (intentScope && body.mediaIntent == .sourceVideo)
      else { throw DraftPublicationError.unconfirmed }
    }
    guard (body.target.communityDestination != nil) == requiresCommunityVerification,
      !requiresCommunityVerification || !requiresMediaVerification
    else { throw DraftPublicationError.unconfirmed }
    if requiresCommunityVerification, !body.attachments.isEmpty {
      guard PostMediaComposition.classify(body.attachments) == .photoVideo,
        body.attachments.allSatisfy({ $0.upload != nil })
      else { throw DraftPublicationError.unconfirmed }
    }
    let receipt = DraftPublicationReceipt(
      attempt: UUID(), owner: owner, draftID: draft.id, revision: row.revision,
      fingerprint: fingerprint, mediaVerification: requiresMediaVerification ? .pending : nil,
      communityVerification: requiresCommunityVerification ? .pending : nil,
      options: body.effectiveOptions.isDefault ? nil : body.effectiveOptions)
    body.publication = receipt
    let payload = try JSONEncoder().encode(body)
    row.payload = payload
    try commitPublication()
    return receipt
  }

  func confirmDraftPublication(
    _ receipt: DraftPublicationReceipt, post: PostIdentity, owner: AccountRef
  ) throws {
    try validateDraftOwner(owner)
    guard receipt.owner.id == owner.id else { throw DraftError.wrongOwner }
    guard receipt.owner == owner else { throw DraftError.superseded }
    guard !post.postID.isEmpty else { throw PersistenceError.corruptRecord }
    let row = try publicationRow(receipt.draftID, owner: owner)
    var body = try draftPayload(row)
    guard let stored = body.publication, stored.matchesAttempt(receipt),
      receipt.post == nil || receipt.post == post,
      stored.post == nil || stored.post == post
    else { throw DraftError.changed }
    if stored.post == post { return }
    body.publication = DraftPublicationReceipt(
      attempt: stored.attempt, owner: stored.owner, draftID: stored.draftID,
      revision: stored.revision, fingerprint: stored.fingerprint, post: post,
      mediaVerification: stored.mediaVerification,
      communityVerification: stored.communityVerification, options: stored.options)
    row.payload = try JSONEncoder().encode(body)
    try commitPublication()
  }

  func confirmDraftMediaVerification(_ receipt: DraftPublicationReceipt, owner: AccountRef) throws {
    try validateDraftOwner(owner)
    guard receipt.owner.id == owner.id else { throw DraftError.wrongOwner }
    let row = try publicationRow(receipt.draftID, owner: owner)
    var body = try draftPayload(row)
    guard body.threadID == nil else { throw ThreadDraftError.linkedItem }
    guard let stored = body.publication, stored.matchesAttempt(receipt),
      let post = stored.post, receipt.post == nil || receipt.post == post,
      stored.mediaVerification != nil, row.revision == stored.revision,
      try body.publicationFingerprint() == stored.fingerprint
    else { throw DraftPublicationError.unconfirmed }
    if stored.mediaVerification == .confirmed { return }
    body.publication = DraftPublicationReceipt(
      attempt: stored.attempt, owner: stored.owner, draftID: stored.draftID,
      revision: stored.revision, fingerprint: stored.fingerprint, post: post,
      mediaVerification: .confirmed, communityVerification: stored.communityVerification,
      options: stored.options)
    row.payload = try JSONEncoder().encode(body)
    try commitPublication()
  }

  func confirmDraftCommunityVerification(_ receipt: DraftPublicationReceipt, owner: AccountRef)
    throws
  {
    try validateDraftOwner(owner)
    guard receipt.owner.id == owner.id else { throw DraftError.wrongOwner }
    let row = try publicationRow(receipt.draftID, owner: owner)
    var body = try draftPayload(row)
    guard let stored = body.publication, stored.matchesAttempt(receipt),
      let post = stored.post, receipt.post == nil || receipt.post == post,
      stored.communityVerification != nil, body.target.communityDestination != nil,
      row.revision == stored.revision,
      try body.publicationFingerprint() == stored.fingerprint
    else { throw DraftPublicationError.unconfirmed }
    if stored.communityVerification == .confirmed { return }
    body.publication = DraftPublicationReceipt(
      attempt: stored.attempt, owner: stored.owner, draftID: stored.draftID,
      revision: stored.revision, fingerprint: stored.fingerprint, post: post,
      mediaVerification: stored.mediaVerification, communityVerification: .confirmed,
      options: stored.options)
    row.payload = try JSONEncoder().encode(body)
    try commitPublication()
  }

  func acknowledgeDraftPublication(_ id: UUID, attempt: UUID, owner: AccountRef) throws -> Draft {
    try validateDraftOwner(owner)
    let row = try publicationRow(id, owner: owner)
    var body = try draftPayload(row)
    guard body.threadID == nil else { throw ThreadDraftError.linkedItem }
    guard let stored = body.publication, stored.attempt == attempt, stored.post == nil else {
      throw DraftError.changed
    }
    body.publication = nil
    let payload = try JSONEncoder().encode(body)
    row.payload = payload
    row.revision = UUID()
    row.updatedAt = Date()
    try commitPublication()
    return Draft(
      id: row.draftID, owner: owner.id, target: body.target, text: body.text,
      attachments: body.attachments, poll: body.poll,
      updatedAt: row.updatedAt, revision: row.revision, options: body.effectiveOptions,
      videoSource: body.videoSource, unsent: body.unsent)
  }

  /// Drops a pending attempt that provably never reached transport. Only called when the
  /// coordinator recorded no dispatch and no post, so no write can exist on X. It never
  /// applies to a dispatched attempt.
  func abandonDraftPublication(
    _ id: UUID, attempt: UUID, owner: AccountRef
  ) throws -> Draft {
    try validateDraftOwner(owner)
    let row = try publicationRow(id, owner: owner)
    var body = try draftPayload(row)
    guard body.threadID == nil else { throw ThreadDraftError.linkedItem }
    guard let stored = body.publication, stored.attempt == attempt, stored.post == nil,
      !stored.verificationPending || stored.post == nil
    else { throw DraftError.changed }
    body.publication = nil
    row.payload = try JSONEncoder().encode(body)
    row.revision = UUID()
    row.updatedAt = Date()
    try commitPublication()
    return Draft(
      id: row.draftID, owner: owner.id, target: body.target, text: body.text,
      attachments: body.attachments, poll: body.poll, updatedAt: row.updatedAt,
      revision: row.revision, options: body.effectiveOptions, videoSource: body.videoSource,
      unsent: body.unsent)
  }

  /// The author saw their reply on the service. Never manufacture a remote post ID.
  /// A later edit remains a local draft. Never erase a newer editor's revision.
  package func finishReviewedReply(
    _ id: UUID, attempt: UUID, revision: UUID, owner: AccountRef
  ) throws -> [DraftAttachment] {
    try validateDraftOwner(owner)
    let row = try publicationRow(id, owner: owner)
    let body = try draftPayload(row)
    guard case .reply = body.target, body.threadID == nil, body.unsent == nil,
      row.revision == revision, let receipt = body.publication,
      receipt.attempt == attempt, receipt.post == nil
    else { throw DraftError.changed }
    if try body.publicationFingerprint() != receipt.fingerprint {
      _ = try acknowledgeDraftPublication(id, attempt: attempt, owner: owner)
      return []
    }
    return try removePublishedDraft(row, body: body, owner: owner)
  }

  func completeDraftPublication(_ receipt: DraftPublicationReceipt, owner: AccountRef) throws
    -> [DraftAttachment]
  {
    try validateDraftOwner(owner)
    guard receipt.owner.id == owner.id else { throw DraftError.wrongOwner }
    guard let row = try draftRow(receipt.draftID) else { return [] }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    let body = try draftPayload(row)
    guard body.unsent == nil else { throw DraftPublicationError.unconfirmed }
    guard body.threadID == nil else { throw ThreadDraftError.linkedItem }
    guard let stored = body.publication, stored.matchesAttempt(receipt),
      receipt.post == nil || receipt.post == stored.post
    else { throw DraftError.changed }
    guard stored.post != nil, !stored.verificationPending else {
      throw DraftPublicationError.unconfirmed
    }
    guard row.revision == stored.revision,
      try body.publicationFingerprint() == stored.fingerprint
    else { throw DraftError.changed }
    return try removePublishedDraft(row, body: body, owner: owner)
  }

  private func removePublishedDraft(_ row: DraftRecord, body: DraftPayload, owner: AccountRef)
    throws -> [DraftAttachment]
  {
    let unreferenced = try unreferencedAttachments(of: row)
    let files = body.allAttachments.filter { unreferenced.contains($0.id) }
    do {
      try deleteUploadRows(forDraftAttachments: unreferenced, owner: owner)
      modelContext.delete(row)
      try commitPublication()
    } catch {
      modelContext.rollback()
      throw error
    }
    return files
  }
}
