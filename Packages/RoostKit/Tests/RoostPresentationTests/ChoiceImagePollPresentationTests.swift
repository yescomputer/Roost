import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import Testing

@testable import RoostUI

struct ChoiceImagePollPresentationTests {
  private let environment = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)

  @Test func deadlineClosesVotingWithoutManufacturingFinalCountsOrLosingTheSelection() {
    let deadline = Date(timeIntervalSince1970: 1000)
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let author = UserIdentity(userID: "author")
    for votes: Int? in [nil, 0, 7] {
      let poll = PostPoll(
        id: "SYNTHETIC-deadline",
        choices: [
          .init(id: "choice1", label: "One", votes: votes),
          .init(id: "choice2", label: "Two", votes: votes),
        ], endsAt: deadline, countsAreFinal: false, name: "poll2choice_text_only",
        api: "capi://passthrough/1", selectionIsValid: true)
      #expect(!PostPollView.hasEnded(poll, now: deadline.addingTimeInterval(-0.001)))
      #expect(
        PollProtocol.canVote(
          in: poll, author: author, owner: owner, now: deadline.addingTimeInterval(-0.001)))
      for now in [deadline, deadline.addingTimeInterval(1)] {
        #expect(PostPollView.hasEnded(poll, now: now))
        #expect(!PollProtocol.canVote(in: poll, author: author, owner: owner, now: now))
        #expect(PostPollView.hasEnded(poll.selecting("choice1"), now: now))
      }
      #expect(poll.countsAreFinal == false && poll.totalVotes == votes.map { $0 * 2 })
    }
    let final = PostPoll(id: "SYNTHETIC-final", choices: [], countsAreFinal: true)
    let unknown = PostPoll(id: "SYNTHETIC-unknown", choices: [])
    #expect(PostPollView.hasEnded(final, now: deadline))
    #expect(!PostPollView.hasEnded(unknown, now: deadline))
  }

  @Test func cachedChoiceImagesKeepOwnerAndRejectUnsafeURLsAtPresentation() throws {
    let owner = AccountRef(id: AccountID(userID: "image-reader-one"), sessionGeneration: 1)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    let image = PostCard.Image(
      url: try #require(URL(string: "https://roost-synthetic.invalid/choice.png")),
      width: 160, height: 160, alt: nil)
    let request = try #require(
      PostPollView.imageRequest(
        image, owner: owner, preference: .auto, environment: environment,
        availableWidth: 400, scale: 3))
    let next = try #require(
      PostPollView.imageRequest(
        image, owner: replacement, preference: .auto, environment: environment,
        availableWidth: 400, scale: 3))
    #expect(request.access == .account(owner) && request.maximumDimension == 1280)
    #expect(request.identity != next.identity)
    for unsafe in [
      "http://example.invalid/photo.png", "https://user:password@example.invalid/photo.png",
    ] {
      let candidate = PostCard.Image(
        url: try #require(URL(string: unsafe)), width: 160, height: 160, alt: nil)
      #expect(
        PostPollView.imageRequest(
          candidate, owner: owner, preference: .auto, environment: environment,
          availableWidth: 400, scale: 3) == nil)
    }
  }

  @Test func completeImagePollCanVoteWithoutInventingCounts() throws {
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let author = UserIdentity(userID: "other-author")
    let image = PostCard.Image(
      url: try #require(URL(string: "https://roost-synthetic.invalid/choice.png")),
      width: 160, height: 160, alt: nil)
    let poll = PostPoll(
      id: "card://synthetic-image",
      choices: [
        .init(id: "choice1", label: "A walk", image: image),
        .init(id: "choice2", label: "A book", image: image),
      ], endsAt: Date().addingTimeInterval(3600), countsAreFinal: false,
      name: "1906814671912599552:poll_choice_images", api: "capi://passthrough/1",
      selectionIsValid: true)
    #expect(poll.isChoiceImagePoll && poll.totalVotes == nil)
    #expect(PostPollView.fraction(poll.choices[0], in: poll) == nil)
    #expect(PollProtocol.canVote(in: poll, author: author, owner: owner))
    let text = PostPoll(
      id: "card://synthetic-text",
      choices: [
        .init(id: "choice1", label: "A walk", votes: 7),
        .init(id: "choice2", label: "A book", votes: 3),
      ], endsAt: Date().addingTimeInterval(3600), countsAreFinal: false,
      name: "poll2choice_text_only", api: "capi://passthrough/1", selectionIsValid: true)
    #expect(PollProtocol.canVote(in: text, author: author, owner: owner))
    #expect(PostPollView.fraction(text.choices[0], in: text) == 0.7)
  }

  @Test @MainActor func selectedImageChoiceUsesStableIDDespiteDisplayOrder() throws {
    let image = PostCard.Image(
      url: try #require(URL(string: "https://roost-synthetic.invalid/choice.png")),
      width: 160, height: 160, alt: nil)
    let poll = PostPoll(
      id: "card://synthetic-image-order",
      choices: [
        .init(id: "choice4", label: "First displayed image", image: image),
        .init(id: "choice1", label: "Second displayed image", image: image),
      ], name: "1906814671912599552:poll_choice_images",
      api: "capi://passthrough/1", selectedChoiceID: "choice4", selectionIsValid: true)
    let model = PollVotingModel(coordinator: nil)
    #expect(model.selection(in: poll, target: nil) == "choice4")
    #expect(PostPollView.fraction(poll.choices[0], in: poll) == nil)
  }

  @Test func leadingChoicesAreTheTopVoteCountsAndBarsKeepTheTrueShare() {
    let poll = PostPoll(
      id: "SYNTHETIC-leaders",
      choices: [
        .init(id: "a", label: "A", votes: 6), .init(id: "b", label: "B", votes: 3),
        .init(id: "c", label: "C", votes: 6), .init(id: "d", label: "D", votes: 0),
      ])
    #expect(PostPollView.leaders(in: poll) == ["a", "c"])
    // The leader's bar is its real share, not stretched to the full width.
    #expect(PostPollView.fraction(poll.choices[0], in: poll) == 0.4)
    let empty = PostPoll(
      id: "SYNTHETIC-empty", choices: [.init(id: "a", label: "A", votes: 0)])
    #expect(PostPollView.leaders(in: empty).isEmpty)
  }
}
