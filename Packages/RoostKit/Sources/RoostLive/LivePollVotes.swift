import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// Single request, no redirect or challenge replay. The coordinator owns the durable claim.
public struct LivePollVotes: PollVotePerforming {
  private let sender: LiveRequestSender
  private let catalog: ReviewedPollVoteCatalog

  public init(
    context: LiveRequestContext,
    catalog: ReviewedPollVoteCatalog = .init()
  ) {
    sender = context.sender
    self.catalog = catalog
  }

  public func vote(
    _ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity,
    owner: AccountRef
  ) async throws -> PostPoll {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = try catalog.profile(browser: browser, poll: poll),
      sender.permits(profile.endpoint, bearer: .webClient)
    else { throw PollVoteError.unavailable }
    let body = try profile.body(choice, poll, post)
    try Task.checkCancellation()
    let endpoint = profile.endpoint
    return try await sender.send(
      endpoint, bearer: .webClient, owner: owner, browser: browser, scope: .background,
      challengePolicy: .stopWithoutReplay, record: { record(failure: $0, status: $1) },
      build: { .post(endpoint.baseURL, body: body, contentType: profile.contentType) },
      decode: { envelope in
        guard let value = envelope.data, let status = envelope.error.transportStatus else {
          throw PollVoteError.unconfirmed
        }
        return try PollVoteConfirmation.decode(
          value, httpStatus: status,
          expected: poll, choiceID: choice.rawValue)
      })
  }

  private func record(failure: (any Error)?, status: Int?) {
    sender.recordPublishing(
      contractID: "X-CARD-01", kind: "poll-vote", failure: failure, status: status)
  }
}
