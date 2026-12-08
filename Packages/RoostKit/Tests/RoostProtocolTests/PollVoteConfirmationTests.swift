import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct PollVoteConfirmationTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/PollVoting"))
    return try #require(
      JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).at(["payload"]))
  }
  private func expected(count: Int = 2, id: String = "card://synthetic-poll") -> PostPoll {
    PostPoll(
      id: id, choices: (1...count).map { .init(id: "choice\($0)", label: "Option \($0)") },
      endsAt: Date.distantFuture, countsAreFinal: false, name: "poll\(count)choice_text_only",
      api: "capi://passthrough/1", selectionIsValid: true)
  }

  private func expectedImages() -> PostPoll {
    let dimensions = [(258, 387), (596, 335), (365, 547), (387, 516)]
    return PostPoll(
      id: "card://synthetic-image-vote-four",
      choices: (1...4).map { index in
        .init(
          id: "choice\(index)", label: "Option \(index)",
          image: .init(
            url: URL(string: "https://example.invalid/choice\(index)_image_large.png")!,
            width: dimensions[index - 1].0, height: dimensions[index - 1].1, alt: nil))
      }, endsAt: Date.distantFuture, countsAreFinal: false,
      name: "1906814671912599552:poll_choice_images", api: "capi://passthrough/1",
      selectionIsValid: true)
  }

  @Test func observedImageConfirmationBindsAllImagesAndStableChoice() throws {
    let result = try PollVoteConfirmation.decode(
      fixture("vote-image-web"), httpStatus: 200, expected: expectedImages(), choiceID: "choice4")
    #expect(result.selectedChoiceID == "choice4" && result.selectionIsValid == true)
    #expect(result.choices.map(\.image) == expectedImages().choices.map(\.image))
    #expect(result.choices.map(\.votes) == [177, 1178, 207, 340])
    #expect(result.totalVotes == 1902 && result.countsAreFinal == false)
  }

  @Test(arguments: ["vote-image-missing-selection", "vote-image-different-image"])
  func imageCountsOrChangedImageCannotConfirmAVote(_ name: String) throws {
    #expect(throws: PollVoteConfirmationError.self) {
      try PollVoteConfirmation.decode(
        fixture(name), httpStatus: 200, expected: expectedImages(), choiceID: "choice4")
    }
  }

  @Test func imageConfirmationRejectsWrongCardTypeChoiceAPIAndCounterType() throws {
    let value = try fixture("vote-image-web")
    #expect(throws: PollVoteConfirmationError.self) {
      try PollVoteConfirmation.decode(
        value, httpStatus: 200, expected: expectedImages(), choiceID: "choice2")
    }
    for field in ["url", "name", "api", "choice_count", "choice4_label", "choice4_count"] {
      var root = try #require(value.objectValue)
      var card = try #require(root["card"]?.objectValue)
      if field == "url" || field == "name" {
        card[field] = .string(field == "url" ? "card://different" : "poll4choice_text_only")
      } else {
        var bindings = try #require(card["binding_values"]?.objectValue)
        bindings[field] =
          field == "choice4_count"
          ? .object(["type": .string("STRING"), "string_value": .integer(340)])
          : .object(["type": .string("STRING"), "string_value": .string("different")])
        card["binding_values"] = .object(bindings)
      }
      root["card"] = .object(card)
      #expect(throws: PollVoteConfirmationError.self) {
        try PollVoteConfirmation.decode(
          .object(root), httpStatus: 200, expected: expectedImages(), choiceID: "choice4")
      }
    }
  }

  @Test(arguments: ["vote-web", "vote-roost"])
  func observedConfirmationBindsCardChoiceAndExactCounts(_ name: String) throws {
    let value = try fixture(name)
    let selected = name == "vote-roost" ? "choice2" : "choice1"
    let counts = name == "vote-roost" ? [152, 71] : [40, 31]
    let result = try PollVoteConfirmation.decode(
      value, httpStatus: 200, expected: expected(), choiceID: selected)
    #expect(result.selectedChoiceID == selected && result.selectionIsValid == true)
    #expect(result.choices.map(\.votes) == counts)
    #expect(result.totalVotes == counts.reduce(0, +) && result.countsAreFinal == false)
  }

  @Test(arguments: ["vote-missing-selection", "vote-error"])
  func successStatusWithoutConfirmationIsRejected(_ name: String) throws {
    #expect(throws: PollVoteConfirmationError.self) {
      try PollVoteConfirmation.decode(
        fixture(name), httpStatus: 200,
        expected: expected(), choiceID: "choice1")
    }
  }

  @Test func otherCardChoiceLabelOrHTTPStatusCannotConfirm() throws {
    let value = try fixture("vote-web")
    for status in [201, 204, 403, 429, 500] {
      #expect(throws: PollVoteConfirmationError.self) {
        try PollVoteConfirmation.decode(
          value, httpStatus: status, expected: expected(), choiceID: "choice1")
      }
    }
    #expect(throws: PollVoteConfirmationError.self) {
      try PollVoteConfirmation.decode(
        value, httpStatus: 200,
        expected: expected(id: "card://different"), choiceID: "choice1")
    }
    #expect(throws: PollVoteConfirmationError.self) {
      try PollVoteConfirmation.decode(
        value, httpStatus: 200, expected: expected(), choiceID: "choice2")
    }
    var root = try #require(value.objectValue)
    var card = try #require(root["card"]?.objectValue)
    var bindings = try #require(card["binding_values"]?.objectValue)
    bindings["choice1_label"] = .object([
      "type": .string("STRING"), "string_value": .string("Changed"),
    ])
    card["binding_values"] = .object(bindings)
    root["card"] = .object(card)
    #expect(throws: PollVoteConfirmationError.self) {
      try PollVoteConfirmation.decode(
        .object(root), httpStatus: 200, expected: expected(), choiceID: "choice1")
    }
  }

  @Test(arguments: [3, 4])
  func sameFormSupportsExistingTextCardBindingsWithoutDroppingOptions(_ count: Int) throws {
    var root = try #require(fixture("vote-web").objectValue)
    var card = try #require(root["card"]?.objectValue)
    var bindings = try #require(card["binding_values"]?.objectValue)
    for i in 3...count {
      bindings["choice\(i)_label"] = .object([
        "type": .string("STRING"), "string_value": .string("Option \(i)"),
      ])
      bindings["choice\(i)_count"] = .object([
        "type": .string("STRING"), "string_value": .string("2"),
      ])
    }
    bindings["selected_choice"] = .object([
      "type": .string("STRING"), "string_value": .string(String(count)),
    ])
    card["binding_values"] = .object(bindings)
    card["name"] = .string("poll\(count)choice_text_only")
    root["card"] = .object(card)
    let result = try PollVoteConfirmation.decode(
      .object(root), httpStatus: 200,
      expected: expected(count: count), choiceID: "choice\(count)")
    #expect(result.choices.count == count && result.selectedChoiceID == "choice\(count)")
  }
}
