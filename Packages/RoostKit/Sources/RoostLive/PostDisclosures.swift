import Foundation
import RoostContracts
public import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization

/// Reads the account's own post and changes its content declarations. The add operation is
/// also the way X removes one of two declarations: it re-sends the remaining object. The
/// delete operation only appears when nothing remains. X's `"Done"` confirms the requested
/// set; the sheet's opening read already established that the declarations are editable.
public struct LivePostDisclosureManager: ContentDisclosureManaging {
  private let sender: LiveRequestSender
  private let verifier: any ThreadPostVerifying
  public init(context: LiveRequestContext, verifier: any ThreadPostVerifying) {
    sender = context.sender
    self.verifier = verifier
  }

  public func refreshDisclosure(_ target: PostManagementTarget) async throws -> DisclosureSnapshot {
    let detail = try await ownPost(target)
    guard let disclosure = Self.value(detail.disclosure) else {
      throw PostManagementError.unconfirmed
    }
    return DisclosureSnapshot(target: target, disclosure: disclosure)
  }

  public func changeDisclosure(_ desired: ContentDisclosure, target: PostManagementTarget)
    async throws -> DisclosureSnapshot
  {
    // An author declaration written here is attributed to the author.
    let desired = ContentDisclosure(
      paidPromotion: desired.paidPromotion, aiGeneratedMedia: desired.aiGeneratedMedia,
      aiDetectionSource: desired.aiGeneratedMedia ? "UserDeclared" : nil)
    guard let browser = await sender.service.browserProfile(for: target.owner) else {
      throw PostManagementError.unavailable
    }
    let change = DraftPostOptions.disclosureChange(to: desired)
    let recordID: EndpointID = change == .delete ? .xgql119Web1 : .xgql118Web1
    guard let record = EndpointRegistry.bundled.reviewed(recordID),
      let url = URL(string: record.url)
    else { throw PostManagementError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: true, maximumBytes: 1024 * 1024,
      timeout: "content-disclosure-change")
    let bearer: TimelineBearer = record.bearer == .webClient ? .webClient : .none
    let transactionIDs = record.transactionID == .required
    guard sender.permits(endpoint, bearer: bearer, transactionIDs: transactionIDs) else {
      throw PostManagementError.unavailable
    }
    var values: [String: JSONValue] = ["tweet_id": .string(target.post.postID)]
    switch change {
    case .add(let disclosure):
      if disclosure.aiGeneratedMedia {
        values["ai_generated_disclosure"] = .object([
          "has_ai_generated_media": .bool(true)
        ])
      }
      if disclosure.paidPromotion {
        values["advertising_disclosure"] = .object(["is_paid_promotion": .bool(true)])
      }
    case .delete: break
    }
    let payload = try record.graphQLPayload(adding: values)
    let root =
      change == .delete
      ? "tweet_add_content_disclosure_delete" : "tweet_add_content_disclosure_put"
    let dispatched = Mutex(false)
    do {
      try await sender.send(
        endpoint, bearer: bearer, transactionIDs: transactionIDs, owner: target.owner,
        browser: browser,
        challengePolicy: .stopWithoutReplay, wasDispatched: { dispatched.withLock { $0 = true } },
        record: {
          self.record(
            change == .delete ? "delete" : "add", contract: record.contractID, failure: $0,
            status: $1)
        },
        build: { try .graphQL(endpoint, payload: payload, headers: record.contentTypeHeader) },
        decode: { envelope in
          guard envelope.error.transportStatus == 200,
            envelope.data?.at([root]) == .string("Done")
          else { throw PostManagementError.unconfirmed }
        })
    } catch {
      throw LiveReplyPermissions.preAck(
        error, wasDispatched: dispatched.withLock { $0 })
    }
    return DisclosureSnapshot(target: target, disclosure: desired)
  }

  private func ownPost(_ target: PostManagementTarget) async throws -> ThreadPostDetail {
    let value = try await verifier.detail(target.post, owner: target.owner)
    // The own-post menu on a warned photo still offers Add/remove content disclosure (observed
    // 2026-10-20). A visibility wrapper closes ordinary reply management but not this one.
    guard value.post == target.post, value.author.userID == target.owner.id.userID,
      value.managementAvailable || value.contentWarningVisible
    else { throw PostManagementError.unavailable }
    return value
  }

  static func value(_ field: FieldInput<ContentDisclosure>) -> ContentDisclosure? {
    switch field {
    case .value(let value): value
    case .null: ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false)
    case .missing: nil
    }
  }

  static func same(_ left: ContentDisclosure, _ right: ContentDisclosure) -> Bool {
    left.paidPromotion == right.paidPromotion
      && left.aiGeneratedMedia == right.aiGeneratedMedia
  }

  private func record(_ action: String, contract: String, failure: (any Error)?, status: Int?) {
    sender.recordPostManagement(
      contractID: contract, action: "disclosure-" + action, failure: failure, status: status)
  }
}
