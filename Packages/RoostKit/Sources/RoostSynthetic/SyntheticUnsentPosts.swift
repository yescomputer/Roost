#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLive
  import RoostNetworking
  import RoostPlatform
  import RoostProtocol

  /// Explicit local-only saved-post backend. No transport, WebView, credential or external
  /// resource is used. It is installed by the synthetic reading configuration, never production.
  actor SyntheticUnsentPosts: UnsentPostServing {
    enum Behaviour: String, Sendable {
      case success, refusal, unknown, candidates, loading, media
      case noMatch = "no-match"
      case readError = "read-error"
      case sourceCleanup = "source-cleanup"
      case partialDelete = "partial-delete"
    }
    private let behaviour: Behaviour
    private let service: AccountService
    private var accounts: [AccountID: [UnsentKind: [UnsentPost]]] = [:]
    private var sequence = 0
    private var readStarted = false
    private var cleanupRefused = false
    init(service: AccountService, behaviour: Behaviour = .success) {
      self.service = service
      self.behaviour = behaviour
    }
    func list(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost] {
      guard await service.browserProfile(for: owner) != nil else { throw OwnershipError.superseded }
      if !readStarted {
        readStarted = true
        if behaviour == .readError { throw URLError(.notConnectedToInternet) }
        if behaviour == .loading { try await Task.sleep(for: .seconds(3)) }
      }
      if accounts[owner.id] == nil {
        accounts[owner.id] = [
          .draft: [
            UnsentPost(
              id: "SYNTHETIC-X-draft", kind: .draft, content: .text("SYNTHETIC X draft"),
              authorID: owner.id.userID)
          ],
          .scheduled: [
            UnsentPost(
              id: "SYNTHETIC-scheduled", kind: .scheduled,
              content: .text("SYNTHETIC scheduled post"),
              executeAtSeconds: Int64(Date().addingTimeInterval(7 * 86400).timeIntervalSince1970),
              state: .scheduled)
          ],
        ]
        if behaviour == .partialDelete {
          accounts[owner.id]?[.draft]?.append(
            UnsentPost(
              id: "SYNTHETIC-X-draft-pending", kind: .draft,
              content: .text("SYNTHETIC X draft still needing a check"),
              authorID: owner.id.userID))
        }
      }
      var rows = accounts[owner.id]?[kind] ?? []
      if behaviour == .media, kind == .draft, let first = rows.first {
        var content = first.content
        content.fields["media_ids"] = .array([.string("SYNTHETIC-media")])
        rows[0] = UnsentPost(
          id: first.id, kind: first.kind, content: content, authorID: owner.id.userID)
      }
      return rows
    }
    func write(
      _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
      owner: AccountRef,
      beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: @escaping @Sendable () -> Void
    ) async throws -> String? {
      try LiveUnsentPosts.validate(operation, content: content, expected: expected, now: Date())
      let before = try await list(operation.kind, owner: owner)
      guard expected.allSatisfy({ before.contains($0) }) else { throw UnsentError.changed }
      try await beforeSend()
      try Task.checkCancellation()
      guard await service.browserProfile(for: owner) != nil else { throw OwnershipError.superseded }
      // A synthetic dispatch is the explicitly configured local backend's mutation boundary.
      onDispatched()
      let refuseCleanup =
        behaviour == .sourceCleanup && !cleanupRefused
        && operation == .deletePublishedDraft(operation.targetIDs.first ?? "")
      if refuseCleanup { cleanupRefused = true }
      if behaviour == .refusal || refuseCleanup {
        throw RequestFailure.envelope(
          ErrorEnvelope(
            transportStatus: 200, transportFailure: nil,
            serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
            credentialRevision: 1, partialData: false))
      }
      if behaviour == .noMatch { throw URLError(.timedOut) }
      sequence += 1
      let id = operation.isCreate ? "SYNTHETIC-unsent-\(sequence)" : operation.targetIDs.first
      if operation.isDelete {
        let deletedIDs: [String]
        if behaviour == .partialDelete, case .deleteDrafts(let ids) = operation, ids.count > 1 {
          // An ACK alone does not prove that every member disappeared. The real coordinator
          // reads this local list and derives each member's confirmation independently.
          deletedIDs = Array(ids.prefix(1))
        } else {
          deletedIDs = operation.targetIDs
        }
        accounts[owner.id]?[operation.kind]?.removeAll { deletedIDs.contains($0.id) }
      } else if let id {
        accounts[owner.id]?[operation.kind]?.removeAll { $0.id == id }
        accounts[owner.id]?[operation.kind]?.append(
          UnsentPost(
            id: id, kind: operation.kind, content: content,
            executeAtSeconds: operation.executeAtSeconds,
            state: operation.kind == .scheduled ? .scheduled : nil,
            authorID: operation.kind == .draft ? owner.id.userID : nil))
      }
      if behaviour == .candidates, operation.isCreate {
        accounts[owner.id]?[operation.kind]?.append(
          UnsentPost(
            id: "SYNTHETIC-candidate", kind: operation.kind,
            content: content, executeAtSeconds: operation.executeAtSeconds,
            state: operation.kind == .scheduled ? .scheduled : nil,
            authorID: operation.kind == .draft ? owner.id.userID : nil))
      }
      if behaviour == .unknown || behaviour == .candidates { throw URLError(.timedOut) }
      return operation.isCreate ? id : nil
    }
  }
#endif
