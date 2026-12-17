import Foundation
import RoostDomain
import RoostUI
import Testing

@Suite struct ComposerVisibilityTests {
  @Test func pollRequirementPrioritizesNeedsTextOverEmptyChoiceAndClearsWhenComplete() {
    let emptyPoll = DraftPoll(
      choices: [.init(label: ""), .init(label: "")], durationMinutes: 60)
    #expect(ComposerPollRequirement.primary(text: "", poll: emptyPoll) == .needsText)
    #expect(ComposerPollRequirement.primary(text: "  \n ", poll: emptyPoll) == .needsText)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: emptyPoll) == .emptyChoice)

    let partialPoll = DraftPoll(
      choices: [.init(label: "Yes"), .init(label: "   ")], durationMinutes: 60)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: partialPoll) == .emptyChoice)

    let completePoll = DraftPoll(
      choices: [.init(label: "Yes"), .init(label: "No")], durationMinutes: 60)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: completePoll) == nil)
    #expect(ComposerPollRequirement.primary(text: "", poll: completePoll) == .needsText)

    let imagePoll = DraftPoll(
      choices: [.init(label: ""), .init(label: "")], durationMinutes: 60, imageIntent: true)
    #expect(ComposerPollRequirement.primary(text: "", poll: imagePoll) == .needsText)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: imagePoll) == nil)
  }
}
