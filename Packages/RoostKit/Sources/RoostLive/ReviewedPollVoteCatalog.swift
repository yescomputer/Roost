public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct PollVoteRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let contentType: String
  public let body: @Sendable (PollChoiceID, PostPoll, PostIdentity) throws -> Data
}

public struct ReviewedPollVoteCatalog: Sendable {
  private let records: [String: ReviewedEndpoint]
  public init() {
    records = Dictionary(
      uniqueKeysWithValues: EndpointRegistry.bundled.reviewed.map { ($0.id, $0) })
  }
  init(reviewedRecords: [ReviewedEndpoint]) {
    records = Dictionary(uniqueKeysWithValues: reviewedRecords.map { ($0.id, $0) })
  }
  public func profile(browser: BrowserProfile, poll: PostPoll? = nil) throws
    -> PollVoteRequestProfile?
  {
    let imagePoll = poll?.isChoiceImagePoll == true
    let recordID: EndpointID = imagePoll ? .xCard01Web2 : .xCard01Web1
    guard let record = records[recordID.rawValue],
      record.encoding == .form, record.method == "POST", record.response == .json,
      record.bearer == .webClient, record.transactionID == .omitted,
      let url = record.baseURL,
      url.absoluteString == "https://caps.x.com/v2/capi/passthrough/1",
      let contentType = record.headers["content-type"]
    else { return nil }
    return PollVoteRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: false, maximumBytes: 256 * 1024,
        timeout: "web-poll-vote"),
      contentType: contentType,
      body: { choice, poll, post in
        guard let name = poll.name, poll.isChoiceImagePoll == imagePoll,
          PollProtocol.supportsVotingShape(poll),
          poll.api == "capi://passthrough/1", poll.selectedChoiceID == nil,
          poll.selectionIsValid == true, poll.countsAreFinal == false,
          poll.endsAt.map({ $0 > Date() }) == true,
          poll.id.hasPrefix("card://"), (8...2048).contains(poll.id.utf8.count),
          !poll.id.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
          }),
          !post.postID.isEmpty, post.postID.utf8.count <= 256,
          !post.postID.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
          })
        else { throw PollVoteError.unavailable }
        let selected = try PollProtocol.selectedChoice(for: choice, in: poll)
        let fields = try record.variables(adding: [
          "twitter:string:card_uri": .string(poll.id),
          "twitter:long:original_tweet_id": .string(post.postID),
          "twitter:string:response_card_name": .string(name),
          "twitter:string:selected_choice": .string(selected),
        ])
        return FormEncoder.encode(
          try fields.sorted { $0.key < $1.key }.map { key, value in
            guard let text = value.stringValue else { throw PollVoteError.unavailable }
            return FormField(key, text)
          })
      })
  }
}
