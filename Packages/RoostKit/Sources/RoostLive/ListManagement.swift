import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
public import RoostPersistence
import RoostPlatform
import RoostProtocol

enum ListWriteKind: String, Sendable {
  case create, update, delete, addMember, removeMember
  var recordID: EndpointID {
    switch self {
    case .create: .rweb027Web1
    case .update: .rweb029Web1
    case .addMember: .rweb030Web1
    case .removeMember: .rweb031Web1
    case .delete: .rweb032Web1
    }
  }
}

struct ListWriteProfile: Sendable {
  let record: ReviewedEndpoint
  let endpoint: PipelineEndpoint
  let bearer: TimelineBearer
  let transactionIDs: Bool
}

public enum ReviewedListManagementCatalog {

  static func write(_ kind: ListWriteKind, browser: BrowserProfile) throws -> ListWriteProfile {
    guard let record = EndpointRegistry.bundled.reviewed(kind.recordID),
      record.method == "POST", record.encoding == .postObject, record.response == .json,
      record.operationID != nil, let url = record.baseURL
    else { throw ListManagementError.unavailable }
    let expected: Set<String>
    switch kind {
    case .create: expected = ["name", "description", "isPrivate"]
    case .update: expected = ["listId", "name", "description", "isPrivate"]
    case .delete: expected = ["listId"]
    case .addMember, .removeMember: expected = ["listId", "userId"]
    }
    guard Set(record.requestVariables) == expected else { throw ListManagementError.unavailable }
    return ListWriteProfile(
      record: record,
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: true, maximumBytes: 1024 * 1024,
        timeout: "web-list-management-write",
        tolerated: kind == .delete
          ? [] : [ToleratedServiceError(code: 214, field: "default_banner_media_results")]),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required)
  }
}

/// List writes are confirmed from X's mutation response: create, update, and member changes
/// return the list summary X applied, and deletion returns its acknowledgement. Server reads are
/// reserved for explicit recovery of a creation whose response was lost.
public actor LiveListManagement: ListManaging {
  private struct Work: Hashable {
    let owner: AccountRef
    let list: String?
    let user: String?
  }
  private let sender: LiveRequestSender
  private let journal: ListCreationJournal
  private let deletionJournal: ListDeletionJournal
  private var working: Set<Work> = []
  public init(
    context: LiveRequestContext,
    journal: ListCreationJournal,
    deletionJournal: ListDeletionJournal
  ) {
    sender = context.sender
    self.journal = journal
    self.deletionJournal = deletionJournal
  }

  private func begin(_ owner: AccountRef, list: String? = nil, user: String? = nil) throws -> Work {
    let work = Work(owner: owner, list: list, user: user)
    guard working.insert(work).inserted else { throw ListManagementError.unavailable }
    return work
  }

  public func read(_ list: String, owner: AccountRef) async throws -> ListSummary {
    try await readSummary(list, owner: owner, fresh: false)
  }

  private func readSummary(_ list: String, owner: AccountRef, fresh: Bool) async throws
    -> ListSummary
  {
    let data = try await readPayload(list, owner: owner, notBefore: fresh ? .now : nil)
    return try ListManagementProtocol.list(data, path: ["list"], owner: owner.id, requestedID: list)
  }

  private func readPayload(
    _ list: String, owner: AccountRef, notBefore: ContinuousClock.Instant? = nil
  ) async throws
    -> JSONValue
  {
    let query = EntityLookup.listHeader(list).queryIdentity(account: owner.id)
    guard !list.isEmpty, list.utf8.count <= 1024,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb012Web1), browser: browser,
        shape: .listHeader, maximumRedirectHops: 0, maximumAttempts: 1,
        values: { request in
          guard request.query == query, request.direction == .refresh else {
            throw ListManagementError.unavailable
          }
          return ["listId": .string(list)]
        }),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw ListManagementError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: query,
        direction: .refresh, cursor: nil))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, readNotBefore: notBefore,
      challengePolicy: .stopWithoutReplay,
      record: { record(profile.endpoint, operation: "read", failure: $0, status: $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        try Self.validateBannerErrors(envelope.error.serviceErrors)
        guard let data = envelope.data else { throw ListManagementError.unconfirmed }
        return data
      })
  }

  public func create(_ details: ListDetails, owner: AccountRef) async throws -> ListSummary {
    guard details.isValid else { throw ListManagementError.invalidFields }
    let work = try begin(owner)
    defer { working.remove(work) }
    let (profile, browser) = try await writeProfile(.create, owner: owner)
    let payload = try profile.record.graphQLPayload(adding: fields(details))
    let claim = ListCreationClaim(journal: journal, details: details, owner: owner)
    let result: ListSummary
    do {
      result = try await sender.send(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
        owner: owner, browser: browser,
        challengePolicy: .stopWithoutReplay, beforeSend: { try await claim.begin() },
        record: { record(profile.endpoint, operation: "create-ack", failure: $0, status: $1) },
        build: {
          try .graphQL(
            profile.endpoint, payload: payload, headers: profile.record.contentTypeHeader)
        },
        decode: { envelope in
          try Self.validateBannerErrors(envelope.error.serviceErrors)
          guard let data = envelope.data, let path = profile.record.resultPath else {
            throw ListManagementError.rejected
          }
          let result = try ListManagementProtocol.list(data, path: path, owner: owner.id)
          guard result.ownerID == owner.id.userID, details.matches(result) else {
            throw ListManagementError.rejected
          }
          return result
        })
    } catch {
      try await claim.releaseIfUnsent(error)
      throw error
    }
    guard let receipt = try await journal.receipt(owner: owner), receipt.details == details,
      !receipt.confirmed
    else { throw ListManagementError.corruptJournal }
    try await journal.identify(result.id, operation: receipt.operation, owner: owner)
    try await journal.confirm(operation: receipt.operation, owner: owner)
    return result
  }

  /// A receipt identified but not yet confirmed comes from an earlier process; its list is read
  /// once to confirm the owner and details without sending another create.
  public func resumeCreation(owner: AccountRef) async throws -> ListSummary? {
    guard let receipt = try await journal.receipt(owner: owner), !receipt.confirmed else {
      return nil
    }
    guard let list = receipt.listID else { throw ListManagementError.uncertainCreation }
    let work = try begin(owner)
    defer { working.remove(work) }
    let fresh = try await readSummary(list, owner: owner, fresh: true)
    guard fresh.ownerID == owner.id.userID, receipt.details.matches(fresh) else {
      throw ListManagementError.unconfirmed
    }
    try await journal.confirm(operation: receipt.operation, owner: owner)
    return fresh
  }

  public func recoverCreation(_ list: String, owner: AccountRef) async throws -> ListSummary {
    let work = try begin(owner)
    defer { working.remove(work) }
    guard let receipt = try await journal.receipt(owner: owner), !receipt.confirmed,
      receipt.listID == nil || receipt.listID == list
    else { throw ListManagementError.unconfirmed }
    let fresh = try await owned(list, owner: owner)
    guard receipt.details.matches(fresh) else { throw ListManagementError.unconfirmed }
    try await journal.identify(list, operation: receipt.operation, owner: owner)
    try await journal.confirm(operation: receipt.operation, owner: owner)
    return fresh
  }

  public func update(_ list: String, details: ListDetails, owner: AccountRef) async throws
    -> ListSummary
  {
    guard details.isValid else { throw ListManagementError.invalidFields }
    let work = try begin(owner, list: list)
    defer { working.remove(work) }
    let (profile, browser) = try await writeProfile(.update, owner: owner)
    let values = fields(details).merging(["listId": .string(list)]) { _, new in new }
    let payload = try profile.record.graphQLPayload(adding: values)
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { record(profile.endpoint, operation: "update-ack", failure: $0, status: $1) },
      build: {
        try .graphQL(profile.endpoint, payload: payload, headers: profile.record.contentTypeHeader)
      },
      decode: { envelope in
        try Self.validateBannerErrors(envelope.error.serviceErrors)
        guard let data = envelope.data, let path = profile.record.resultPath else {
          throw ListManagementError.rejected
        }
        let result = try ListManagementProtocol.list(
          data, path: path, owner: owner.id, requestedID: list)
        guard result.ownerID == owner.id.userID else { throw ListManagementError.notOwner }
        guard details.matches(result) else { throw ListManagementError.rejected }
        return result
      })
  }

  /// X's `"Done"` acknowledgement confirms the deletion; the journal keeps an acknowledged
  /// deletion from being sent again.
  public func delete(_ list: String, owner: AccountRef) async throws {
    let work = try begin(owner, list: list)
    defer { working.remove(work) }
    if let previous = try await deletionJournal.deletion(list: list, owner: owner),
      previous.acknowledged
    {
      if !previous.confirmed { try await deletionJournal.confirmDeletion(previous, owner: owner) }
      return
    }
    let (profile, browser) = try await writeProfile(.delete, owner: owner)
    let payload = try profile.record.graphQLPayload(adding: ["listId": .string(list)])
    let receipt = try await deletionJournal.claimDeletion(list: list, owner: owner)
    try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { record(profile.endpoint, operation: "delete-ack", failure: $0, status: $1) },
      build: {
        try .graphQL(profile.endpoint, payload: payload, headers: profile.record.contentTypeHeader)
      },
      decode: { envelope in
        guard envelope.error.serviceErrors.isEmpty, profile.record.resultPath == ["list_delete"],
          envelope.data.map(ListManagementProtocol.isDeletionAcknowledged) == true
        else { throw ListManagementError.rejected }
      })
    try await deletionJournal.acknowledgeDeletion(receipt, owner: owner)
    try await deletionJournal.confirmDeletion(receipt, owner: owner)
  }

  /// Reports an acknowledged deletion recorded by an earlier process, without any request.
  public func resumeDeletion(_ list: String, owner: AccountRef) async throws -> Bool {
    let work = try begin(owner, list: list)
    defer { working.remove(work) }
    guard let receipt = try await deletionJournal.deletion(list: list, owner: owner),
      receipt.acknowledged
    else {
      return false
    }
    if !receipt.confirmed { try await deletionJournal.confirmDeletion(receipt, owner: owner) }
    return true
  }

  /// The member write's response carries the list X applied it to; it confirms both the owner and
  /// the change without paging the member directory.
  public func setMember(_ desired: Bool, user: UserIdentity, list: String, owner: AccountRef)
    async throws -> ListSummary
  {
    guard user.provider == owner.id.provider, !user.userID.isEmpty, user.userID.utf8.count <= 1024
    else { throw ListManagementError.unavailable }
    let work = try begin(owner, list: list, user: user.userID)
    defer { working.remove(work) }
    let (profile, browser) = try await writeProfile(
      desired ? .addMember : .removeMember, owner: owner)
    let payload = try profile.record.graphQLPayload(
      adding: ["listId": .string(list), "userId": .string(user.userID)])
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: {
        record(
          profile.endpoint, operation: desired ? "add-member-ack" : "remove-member-ack",
          failure: $0, status: $1)
      },
      build: {
        try .graphQL(profile.endpoint, payload: payload, headers: profile.record.contentTypeHeader)
      },
      decode: { envelope in
        try Self.validateBannerErrors(envelope.error.serviceErrors)
        guard let data = envelope.data, let path = profile.record.resultPath else {
          throw ListManagementError.rejected
        }
        let result = try ListManagementProtocol.list(
          data, path: path, owner: owner.id, requestedID: list)
        guard result.ownerID == owner.id.userID else { throw ListManagementError.notOwner }
        return result
      })
  }

  private func owned(_ list: String, owner: AccountRef) async throws -> ListSummary {
    let value = try await readSummary(list, owner: owner, fresh: true)
    guard value.ownerID == owner.id.userID else { throw ListManagementError.notOwner }
    return value
  }
  private func fields(_ details: ListDetails) -> [String: JSONValue] {
    [
      "name": .string(details.name), "description": .string(details.description),
      "isPrivate": .bool(details.isPrivate),
    ]
  }
  private func writeProfile(_ kind: ListWriteKind, owner: AccountRef) async throws
    -> (ListWriteProfile, BrowserProfile)
  {
    guard let browser = await sender.service.browserProfile(for: owner) else {
      throw ListManagementError.unavailable
    }
    let profile = try ReviewedListManagementCatalog.write(kind, browser: browser)
    guard
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw ListManagementError.unavailable }
    return (profile, browser)
  }
  private nonisolated static func validateBannerErrors(_ errors: [ServiceError]) throws {
    guard errors.allSatisfy(ListAppearanceServiceErrors.accepts)
    else { throw ListManagementError.rejected }
  }
  private nonisolated func record(
    _ endpoint: PipelineEndpoint, operation: String, failure: (any Error)?, status: Int?
  ) {
    sender.recordListManagement(
      contractID: endpoint.key.contractID, operation: operation, failure: failure, status: status)
  }
}

private actor ListCreationClaim {
  let journal: ListCreationJournal
  let details: ListDetails
  let owner: AccountRef
  var operation: UUID?
  init(journal: ListCreationJournal, details: ListDetails, owner: AccountRef) {
    self.journal = journal
    self.details = details
    self.owner = owner
  }
  func begin() async throws {
    operation = try await journal.claim(details, owner: owner).operation
  }
  func releaseIfUnsent(_ error: any Error) async throws {
    guard let operation, let failure = error as? RequestFailure else { return }
    switch failure {
    case .unavailable, .invalidRequest, .scheduling:
      try await journal.releaseUnsent(operation: operation, owner: owner)
    default: break
    }
  }
}
