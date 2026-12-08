public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct PollCardRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let contentType: String
  public let body: @Sendable (PollCardInput) throws -> Data
}

public struct ReviewedPollCardCatalog: Sendable {
  public init() {}

  public func profile(input: PollCardInput, browser: BrowserProfile) -> PollCardRequestProfile? {
    guard input.isSupported else { return nil }
    let id: EndpointID
    let variableDuration = input.durationMinutes != 5
    if input.choiceImageMediaIDs != nil {
      id = .rweb019Web5
    } else if variableDuration {
      id = .rweb019Web4
    } else {
      switch input.labels.count {
      case 2: id = .rweb019Web1
      case 3: id = .rweb019Web2
      case 4: id = .rweb019Web3
      default: return nil
      }
    }
    return try? Self.profile(
      EndpointRegistry.bundled.reviewed(id), browser: browser, choiceCount: input.labels.count,
      variableDuration: variableDuration, choiceImages: input.choiceImageMediaIDs != nil)
  }

  static func profile(
    _ record: ReviewedEndpoint?, browser: BrowserProfile, choiceCount: Int, variableDuration: Bool,
    choiceImages: Bool = false
  ) throws -> PollCardRequestProfile? {
    guard (2...4).contains(choiceCount), let record, record.contractID == "RWEB-019",
      record.profileVersion == (choiceImages ? 5 : variableDuration ? 4 : choiceCount - 1),
      record.method == "POST", record.encoding == .form,
      record.response == .json, record.operationID == nil, record.transactionID == .omitted,
      let url = record.baseURL, let contentType = record.headers["content-type"]
    else { return nil }
    return PollCardRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: false, maximumBytes: 256 * 1024,
        timeout: "web-poll-card"),
      bearer: record.bearer == .webClient ? .webClient : .none, contentType: contentType,
      body: { input in
        guard input.isSupported, input.labels.count == choiceCount,
          (input.durationMinutes != 5) == variableDuration,
          (input.choiceImageMediaIDs != nil) == choiceImages
        else {
          throw PublishingError.unavailable
        }
        var fields: [String: JSONValue] = [
          "twitter:card": .string(
            choiceImages
              ? "1906814671912599552:poll_choice_images"
              : "poll\(choiceCount)choice_text_only"),
          "twitter:api:api:endpoint": .string("1"),
          "twitter:long:duration_minutes": .integer(Int64(input.durationMinutes)),
        ]
        for (index, label) in input.labels.enumerated() {
          fields["twitter:string:choice\(index + 1)_label"] = .string(label)
          if let ids = input.choiceImageMediaIDs {
            fields["twitter:image:choice\(index + 1)_image:src:id"] = .string("mis://" + ids[index])
          }
        }
        let card = JSONValue.object(fields)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(card), as: UTF8.self)
        let values = try record.variables(adding: ["card_data": .string(json)])
        let form = try values.sorted(by: { $0.key < $1.key }).map { key, value in
          guard let text = value.stringValue else { throw PublishingError.unavailable }
          return FormField(key, text)
        }
        return FormEncoder.encode(form)
      })
  }
}

/// Creates an unpublished card through its own account context. Publishing requires a separate
/// confirmed CreateTweet; this executor never sends that operation or retries an uncertain write.
public struct LivePollCardCreator: ChoiceImagePollCardCreating {
  private let sender: LiveRequestSender
  private let catalog = ReviewedPollCardCatalog()

  public init(
    context: LiveRequestContext
  ) {
    sender = context.sender
  }

  public func validateChoiceImageCard(
    labels: [String], durationMinutes: Int, owner: AccountRef
  ) async throws {
    try Task.checkCancellation()
    // Validation-only identifiers never leave this method or fetch web-client material.
    let input = PollCardInput(
      labels: labels, durationMinutes: durationMinutes,
      choiceImageMediaIDs: labels.indices.map { "local-preflight-\($0)" })
    guard input.isSupported, let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.profile(input: input, browser: browser),
      sender.permits(profile.endpoint, bearer: profile.bearer)
    else { throw PublishingError.unavailable }
    _ = try profile.body(input)
    try Task.checkCancellation()
  }

  public func createCard(_ input: PollCardInput, owner: AccountRef) async throws -> CreatedPollCard
  {
    try await createCard(input, owner: owner, onDispatched: {})
  }

  public func createCard(
    _ input: PollCardInput, owner: AccountRef, onDispatched: @escaping @Sendable () -> Void
  ) async throws -> CreatedPollCard {
    try Task.checkCancellation()
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.profile(input: input, browser: browser),
      sender.permits(profile.endpoint, bearer: profile.bearer)
    else { throw PublishingError.unavailable }
    // Reject unsupported input before even fetching web-client material.
    let body = try profile.body(input)
    let endpoint = profile.endpoint
    let card = try await sender.send(
      endpoint, bearer: profile.bearer, owner: owner, browser: browser, scope: .background,
      challengePolicy: .stopWithoutReplay, wasDispatched: onDispatched,
      record: { record(endpoint, failure: $0, status: $1) },
      build: { .post(endpoint.baseURL, body: body, contentType: profile.contentType) },
      decode: { envelope in
        guard let value = envelope.data, let status = envelope.error.transportStatus else {
          throw PollCardCreationError.unconfirmed
        }
        return try PollCardCreation.decode(value, httpStatus: status)
      })
    return CreatedPollCard(creation: card, input: input, owner: owner)
  }

  private func record(_ endpoint: PipelineEndpoint, failure: (any Error)?, status: Int?) {
    sender.recordPublishing(
      contractID: endpoint.key.contractID, kind: "poll-card", failure: failure, status: status)
  }
}
