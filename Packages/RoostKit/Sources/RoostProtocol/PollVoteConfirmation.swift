import Foundation
public import RoostDomain
public import RoostIdentity
import RoostText

public enum PollVoteConfirmationError: Error, Sendable { case unconfirmed }

/// The observed caps response contains a REST card, whose bindings are an object dictionary.
public enum PollVoteConfirmation {
  public static func decode(
    _ value: JSONValue, httpStatus: Int, expected: PostPoll,
    choiceID: String
  ) throws -> PostPoll {
    guard httpStatus == 200,
      [nil, .null, .array([])].contains(value.at(["errors"])),
      [nil, .null].contains(value.at(["error"])),
      var card = value.at(["card"])?.objectValue,
      let bindings = card["binding_values"]?.objectValue, bindings.count <= 128
    else { throw PollVoteConfirmationError.unconfirmed }
    card["binding_values"] = .array(
      bindings.sorted { $0.key < $1.key }.map {
        .object(["key": .string($0.key), "value": $0.value])
      })
    var state = NormalizationState(
      profile: try NormalizationProfile(
        name: "poll-vote", version: 1, timelinePath: [], indexUnit: .utf16),
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "card-decoder"),
          timeline: .card), direction: .refresh, responseRevision: "vote"))
    guard case .value(let normalized) = state.card(.object(["legacy": .object(card)])),
      state.issues.isEmpty, let poll = normalized.poll, poll.id == expected.id,
      poll.name == expected.name, poll.api == expected.api,
      poll.choices.map(\.id) == expected.choices.map(\.id),
      poll.choices.map(\.label) == expected.choices.map(\.label),
      poll.choices.map(\.image) == expected.choices.map(\.image),
      poll.selectedChoiceID == choiceID, poll.selectionIsValid == true,
      expected.choices.contains(where: { $0.id == choiceID })
    else { throw PollVoteConfirmationError.unconfirmed }
    return poll
  }
}
