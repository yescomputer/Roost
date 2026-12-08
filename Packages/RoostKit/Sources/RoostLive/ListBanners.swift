public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostMedia
import RoostNetworking
public import RoostPersistence
import RoostPlatform
import RoostProtocol

public actor LiveListBanners: ListBannerChanging {
  let sender: LiveRequestSender
  let appearance: LiveListAppearance
  let journal: ListBannerJournal
  let uploads: ListBannerUploading
  private var running: Set<AccountRef> = []
  public init(context: LiveRequestContext, journal: ListBannerJournal, wait: ProcessingWaitPolicy) {
    sender = context.sender
    appearance = LiveListAppearance(context: context)
    self.journal = journal
    uploads = ListBannerUploading(sender: context.sender, wait: wait)
  }
  public func pending(listID: String, owner: AccountRef) throws -> ListBannerReceipt? {
    try journal.receipt(listID: listID, owner: owner)
  }
  public func read(_ listID: String, owner: AccountRef, fresh: Bool = false) async throws
    -> ListAppearanceRead
  {
    // Cold start always reads before it considers a saved upload or final mutation.
    let receipt = try journal.receipt(listID: listID, owner: owner)
    let beganDuringWrite = running.contains(owner)
    let read = try await appearance.read(listID, owner: owner, fresh: fresh || receipt != nil)
    if !running.contains(owner), let receipt,
      let current = try journal.receipt(listID: listID, owner: owner),
      current.operation == receipt.operation, read.value.list.ownerID == owner.id.userID,
      Self.canConfirm(
        read, current: current, captured: receipt, beganDuringWrite: beganDuringWrite),
      Self.matches(current, read: read.value)
    {
      let clean = try journal.cleanupTemporary(current, owner: owner)
      try journal.finish(clean, owner: owner)
    }
    return read
  }
  private static func canConfirm(
    _ read: ListAppearanceRead, current: ListBannerReceipt, captured: ListBannerReceipt,
    beganDuringWrite: Bool
  ) -> Bool {
    guard let observation = read.observation else { return false }
    if let fence = current.writeFence, fence.clock == observation.clock,
      fence.sessionGeneration == observation.owner.sessionGeneration
    {
      return observation.sequence > fence.sequence
    }
    if let fence = current.recoveryFence, fence.clock == observation.clock,
      fence.sessionGeneration == observation.owner.sessionGeneration
    {
      return observation.sequence > fence.sequence
    }
    // A prior process/session has no comparable ordinal. Its receipt must already have
    // existed, unchanged, before this independent fresh read, with no active local write.
    // The same conservative rule covers legacy receipts and an interrupted upload.
    return !beganDuringWrite && current == captured
      && (current.writeDispatched || current.recoveryFence != nil)
  }
  public func useCurrent(listID: String, owner: AccountRef) async throws -> ListAppearanceRead {
    guard !running.contains(owner) else { throw ListBannerError.pending }
    let receipt = try journal.receipt(listID: listID, owner: owner)
    let read = try await appearance.read(listID, owner: owner, fresh: true)
    guard read.value.list.ownerID == owner.id.userID, read.value.banner != nil else {
      throw ListBannerError.unavailable
    }
    if let receipt {
      let clean = try journal.cleanupTemporary(receipt, owner: owner)
      try journal.finish(clean, owner: owner)
    }
    return read
  }
  static func matches(_ receipt: ListBannerReceipt, read: ListAppearance) -> Bool {
    switch (receipt.action, read.banner) {
    case (.set, .custom(let id, _)): receipt.mediaID == id
    case (.remove, .defaultImage): true
    default: false
    }
  }
  public func changeBanner(_ file: URL?, listID: String, owner: AccountRef) async
    -> PostActionResult<ListAppearanceRead>
  {
    guard !listID.isEmpty, listID.utf8.count <= 1024, running.insert(owner).inserted else {
      return .init(outcome: .notSent(.unavailable), dispatched: false)
    }
    defer { running.remove(owner) }
    let dispatch = PostActionDispatch()
    let attempt = ListBannerAttempt(
      listID: listID, action: file == nil ? .remove : .set, owner: owner, journal: journal)
    var captured: SessionRequest?
    var acknowledged = false
    do {
      guard try journal.receipt(listID: listID, owner: owner) == nil else {
        throw ListBannerError.pending
      }
      if let file { try ListBannerPreparation.validate(file) }
      guard let browser = await sender.service.browserProfile(for: owner) else {
        throw ListBannerError.unavailable
      }
      let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
      captured = lease
      // The editor's loaded appearance offered this change; the write's own response returns
      // the list X applied it to.
      let mediaID: String?
      if let file {
        mediaID = try await uploads.upload(
          file, owner: owner, attempt: attempt,
          validate: { try await self.sender.service.validateRequest(lease) })
      } else {
        mediaID = nil
      }
      try await sender.service.validateRequest(lease)
      try Task.checkCancellation()
      guard
        let record = EndpointRegistry.bundled.reviewed(file == nil ? .rweb084Web1 : .rweb083Web1),
        let url = record.baseURL
      else { throw ListBannerError.unavailable }
      let endpoint = try record.writeEndpoint(
        url: url, browser: browser, graphQL: true,
        maximumBytes: 1024 * 1024, timeout: "list-banner-change",
        tolerated: [ToleratedServiceError(code: 214, field: "default_banner_media_results")])
      var values: [String: JSONValue] = ["listId": .string(listID)]
      if let mediaID { values["mediaId"] = .string(mediaID) }
      let payload = try record.graphQLPayload(adding: values)
      let ack: ListAppearanceRead = try await sender.send(
        endpoint, bearer: .webClient, transactionIDs: true, owner: owner, browser: browser,
        scope: .background,
        challengePolicy: .stopWithoutReplay,
        beforeSend: {
          try await self.sender.service.validateRequest(lease)
          try attempt.prepareWrite()
        },
        wasDispatched: {
          dispatch.mark()
          attempt.markWriteDispatch(observations: self.sender.observations)
        },
        record: { failure, status in
          self.sender.recordSettings(
            contractID: record.contractID, action: "list-banner-write", failure: failure,
            status: status)
        }, build: { try .graphQL(endpoint, payload: payload, headers: record.contentTypeHeader) },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, envelope.error.decodeIssues.isEmpty,
            envelope.error.serviceErrors.allSatisfy(ListAppearanceServiceErrors.accepts),
            let data = envelope.data
          else { throw RequestFailure.envelope(envelope.error) }
          return ListAppearanceRead(
            value: try ListAppearance.decode(data, owner: owner.id, listID: listID),
            observation: envelope.observation)
        })
      acknowledged = true
      try attempt.checkPersistence()
      guard ack.value.list.ownerID == owner.id.userID,
        ack.value.banner == nil || Self.matches(attempt.receipt, read: ack.value)
      else { throw PostActionDecodeError.incomplete }
      try await sender.service.validateRequest(lease)
      try Task.checkCancellation()
      try attempt.cleanupTemporary()
      try journal.finish(attempt.receipt, owner: owner)
      await sender.service.finishRequest(lease)
      return .init(
        attempt: attempt.receipt.operation, outcome: .confirmed(.ack), dispatched: true,
        value: ack, observation: ack.observation)
    } catch {
      var valid = true
      if let captured {
        do { try await sender.service.validateRequest(captured) } catch { valid = false }
        await sender.service.finishRequest(captured)
      }
      var result: PostActionResult<ListAppearanceRead> = dispatch.failure(
        valid ? error : OwnershipError.superseded, acknowledged: acknowledged)
      do {
        if case .refused = result.outcome {
          try attempt.cleanupTemporary()
          try journal.finish(attempt.receipt, owner: owner)
        } else {
          if dispatch.dispatched || attempt.receipt.uploadDispatched {
            try attempt.requireReconciliation(observations: sender.observations)
          }
          try attempt.releaseIfUndispatched()
        }
      } catch {
        result = .init(
          outcome: dispatch.dispatched ? .unknown : .notSent(.unavailable),
          dispatched: dispatch.dispatched)
      }
      return .init(
        attempt: attempt.receipt.operation, outcome: result.outcome, dispatched: result.dispatched)
    }
  }
}
