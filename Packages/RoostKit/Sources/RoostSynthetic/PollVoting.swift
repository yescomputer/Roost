#if DEBUG
  import Foundation
  import RoostPlatform
  public import RoostDomain
  public import RoostIdentity
  import RoostProtocol

  /// Synthetic confirmation only. Never reaches X, and the refusal has an uncertain outcome.
  public nonisolated struct SyntheticPollVotes: PollVotePerforming {
    private let writes: SyntheticWrites
    public init(writes: SyntheticWrites) { self.writes = writes }
    public func vote(
      _ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity,
      owner: AccountRef
    ) async throws -> PostPoll {
      try await Task.sleep(for: .milliseconds(300))
      if post.postID == "800034" { throw URLError(.timedOut) }
      _ = try PollProtocol.selectedChoice(for: choice, in: poll)
      let result = PostPoll(
        id: poll.id,
        choices: poll.choices.map {
          .init(
            id: $0.id, label: $0.label, votes: $0.id == choice.rawValue ? 1 : 0, image: $0.image)
        }, endsAt: poll.endsAt, durationMinutes: poll.durationMinutes,
        countsAreFinal: false, name: poll.name, api: poll.api,
        selectedChoiceID: choice.rawValue, selectionIsValid: true)
      writes.vote(choice, post: post, account: owner.id)
      return result
    }
  }
#endif
