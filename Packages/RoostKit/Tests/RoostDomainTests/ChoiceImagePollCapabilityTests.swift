import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct ChoiceImagePollCapabilityTests {
  @Test func imageReadCapabilityCannotEnableTheTextVoteRoute() {
    let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
    let now = Date(timeIntervalSince1970: 1000)
    let image = PostPoll(
      id: "card://synthetic-image-poll",
      choices: [.init(id: "choice1", label: "One"), .init(id: "choice2", label: "Two")],
      endsAt: now.addingTimeInterval(86400), durationMinutes: 1440, countsAreFinal: false,
      name: "1906814671912599552:poll_choice_images", api: "capi://passthrough/1",
      selectionIsValid: true)
    #expect(
      !PollProtocol.canVote(
        in: image, author: UserIdentity(userID: "synthetic-other"), owner: owner, now: now))
    let text = PostPoll(
      id: image.id, choices: image.choices, endsAt: image.endsAt,
      durationMinutes: image.durationMinutes, countsAreFinal: image.countsAreFinal,
      name: "poll2choice_text_only", api: image.api, selectionIsValid: true)
    #expect(
      PollProtocol.canVote(
        in: text, author: UserIdentity(userID: "synthetic-other"), owner: owner, now: now))
  }
}
