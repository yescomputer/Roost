public import Foundation
public import RoostIdentity
import RoostLinks
import RoostText

/// A choice binding, independent of the row's position on screen.
public struct PollChoiceID: Hashable, Sendable, Codable {
  public let rawValue: String
  public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct PollVoteTarget: Hashable, Sendable {
  public let owner: AccountRef
  public let post: PostIdentity
  public let cardURI: String
  public init(owner: AccountRef, post: PostIdentity, cardURI: String) {
    self.owner = owner
    self.post = post
    self.cardURI = cardURI
  }
}

public enum PollVoteError: Error, Sendable, Equatable {
  case unknownChoice, alreadyVoted, closed, voteInProgress, unavailable, unconfirmed
  case uncertain, corruptJournal
}

public enum PollProtocol {
  public static func selectedChoice(for id: PollChoiceID, in poll: PostPoll) throws(PollVoteError)
    -> String
  {
    guard (2...4).contains(poll.choices.count),
      Set(poll.choices.map(\.id)) == Set((1...poll.choices.count).map({ "choice\($0)" })),
      poll.choices.contains(where: { $0.id == id.rawValue })
    else { throw .unknownChoice }
    return String(id.rawValue.dropFirst("choice".count))
  }

  /// Complete binding identities and safe media are required even for hand-built/cache snapshots.
  public static func supportsVotingShape(_ poll: PostPoll) -> Bool {
    guard (2...4).contains(poll.choices.count),
      Set(poll.choices.map(\.id)) == Set((1...poll.choices.count).map({ "choice\($0)" })),
      poll.choices.allSatisfy({ !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    else { return false }
    if poll.isChoiceImagePoll {
      return poll.choices.allSatisfy { choice in
        guard let image = choice.image,
          SafeTextURL.parse(image.url.absoluteString) == image.url,
          image.url.scheme?.lowercased() == "https",
          image.width.map({ (1...32768).contains($0) }) == true,
          image.height.map({ (1...32768).contains($0) }) == true
        else { return false }
        return true
      }
    }
    return poll.name == "poll\(poll.choices.count)choice_text_only"
      && poll.choices.allSatisfy { $0.image == nil }
  }

  public static func canVote(
    in poll: PostPoll, author: UserIdentity?, owner: AccountRef,
    now: Date = Date()
  ) -> Bool {
    guard let author, author.userID != owner.id.userID,
      poll.api == "capi://passthrough/1",
      supportsVotingShape(poll),
      (2...4).contains(poll.choices.count), poll.selectionIsValid == true,
      poll.selectedChoiceID == nil, poll.countsAreFinal == false,
      let end = poll.endsAt, end > now
    else { return false }
    return true
  }
}

public struct PollVoteReceipt: Sendable, Equatable, Codable {
  public let choice: PollChoiceID
  /// A submitted receipt blocks replay but is never presented as a confirmed selection.
  public let confirmed: Bool
  public init(choice: PollChoiceID, confirmed: Bool) {
    self.choice = choice
    self.confirmed = confirmed
  }
}

public protocol PollVoteJournaling: Sendable {
  func receipt(for target: PollVoteTarget) async throws -> PollVoteReceipt?
  /// Atomic claim, durably saved before any vote request can be sent.
  func claim(_ choice: PollChoiceID, for target: PollVoteTarget) async throws
  func confirm(_ choice: PollChoiceID, for target: PollVoteTarget) async throws
  /// Reconciles an uncertain claim from a fresh read-only poll card without resending a vote.
  func reconcileConfirmed(_ choice: PollChoiceID, for target: PollVoteTarget) async throws
  /// Only the sender's explicit preflight failure may remove an unsubmitted claim.
  func releaseUnsent(_ choice: PollChoiceID, for target: PollVoteTarget) async throws
}

extension PollVoteJournaling {
  public func reconcileConfirmed(_ choice: PollChoiceID, for target: PollVoteTarget) async throws {
    try await confirm(choice, for: target)
  }
}

public protocol PollVotePerforming: Sendable {
  /// Return the server's confirmed card. `unavailable` must mean no vote request was sent.
  func vote(_ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity, owner: AccountRef)
    async throws -> PostPoll
}

/// One durable attempt per account/card/post. Neither timeouts nor page lifecycle trigger replay.
public actor PollVoteCoordinator {
  private let performer: any PollVotePerforming
  private let journal: any PollVoteJournaling
  private let store: TimelineStore
  private var voting: Set<PollVoteTarget> = []

  public init(
    performer: any PollVotePerforming, journal: any PollVoteJournaling,
    store: TimelineStore
  ) {
    self.performer = performer
    self.journal = journal
    self.store = store
  }

  public func receipt(for target: PollVoteTarget) async throws -> PollVoteReceipt? {
    try await journal.receipt(for: target)
  }

  /// Reconciles an uncertain vote receipt against a fresh read-only poll card without replaying.
  public func reconcile(poll: PostPoll, for target: PollVoteTarget) async throws -> PollVoteReceipt?
  {
    guard let existing = try await journal.receipt(for: target) else { return nil }
    if existing.confirmed { return existing }
    guard poll.id == target.cardURI, let selected = poll.selectedChoiceID,
      poll.choices.contains(where: { $0.id == selected })
    else {
      return existing
    }
    let choice = PollChoiceID(selected)
    try await journal.reconcileConfirmed(choice, for: target)
    try? await store.applyPollVote(poll, post: target.post, account: target.owner)
    return PollVoteReceipt(choice: choice, confirmed: true)
  }

  public func vote(
    _ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity,
    author: UserIdentity?, owner: AccountRef, now: Date = Date()
  ) async throws -> PostPoll {
    guard poll.selectedChoiceID == nil else { throw PollVoteError.alreadyVoted }
    guard poll.countsAreFinal != true, poll.endsAt.map({ $0 > now }) == true else {
      throw PollVoteError.closed
    }
    guard PollProtocol.canVote(in: poll, author: author, owner: owner, now: now) else {
      throw PollVoteError.unavailable
    }
    _ = try PollProtocol.selectedChoice(for: choice, in: poll)
    let target = PollVoteTarget(owner: owner, post: post, cardURI: poll.id)
    guard voting.insert(target).inserted else { throw PollVoteError.voteInProgress }
    defer { voting.remove(target) }
    try await journal.claim(choice, for: target)
    let result: PostPoll
    do {
      result = try await performer.vote(choice, in: poll, post: post, owner: owner)
    } catch PollVoteError.unavailable {
      try await journal.releaseUnsent(choice, for: target)
      throw PollVoteError.unavailable
    } catch {
      // The server may have accepted a request whose response was lost.
      throw error
    }
    guard result.id == poll.id, result.selectedChoiceID == choice.rawValue else {
      throw PollVoteError.unconfirmed
    }
    try await journal.confirm(choice, for: target)
    try await store.applyPollVote(result, post: post, account: owner)
    return result
  }
}
