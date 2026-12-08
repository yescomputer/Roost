import CoreGraphics
import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostText
import RoostUI
import Testing

private actor ImmediateMentionClock: RequestClock {
  func now() -> Duration { .zero }
  func sleep(for duration: Duration) {}
}
private actor HeldMentions: MentionSuggesting {
  private let events = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
  private var pending: [String: CheckedContinuation<[MentionCandidate], any Error>] = [:]
  private(set) var owners: [AccountRef] = []
  func stream() -> AsyncStream<String> { events.stream }
  func mentionSuggestions(prefix: String, owner: AccountRef) async throws -> [MentionCandidate] {
    owners.append(owner)
    return try await withCheckedThrowingContinuation {
      pending[prefix] = $0
      events.continuation.yield(prefix)
    }
  }
  func reply(_ prefix: String, _ candidates: [MentionCandidate]) {
    pending.removeValue(forKey: prefix)?.resume(returning: candidates)
  }
}

@MainActor struct ComposerMentionsTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 4)
  private func candidate(_ name: String) throws -> MentionCandidate {
    try #require(MentionCandidate(id: UserIdentity(userID: name), name: name, username: name))
  }
  private func settled(_ model: ComposerMentionsModel, name: String) async throws {
    while model.candidates.compactMap(\.personUsername).first != name {
      try Task.checkCancellation()
      let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      withObservationTracking {
        _ = model.candidates
      } onChange: {
        pair.continuation.yield(())
        pair.continuation.finish()
      }
      for await _ in pair.stream { break }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func newerTextOwnsSuggestionsAndEveryReadCarriesTheCapturedAccount() async throws {
    let source = HeldMentions()
    var events = await source.stream().makeAsyncIterator()
    let model = ComposerMentionsModel(source: source, owner: owner, clock: ImmediateMentionClock())
    model.update(text: "@a", selection: TextOffsets(2, 2))
    #expect(await events.next() == "a")
    model.update(text: "@b", selection: TextOffsets(2, 2))
    #expect(await events.next() == "b")
    await source.reply("b", [try candidate("beta")])
    try await settled(model, name: "beta")
    await source.reply("a", [try candidate("alpha")])
    #expect(model.query?.prefix == "b")
    #expect(model.candidates.compactMap(\.personUsername) == ["beta"])
    #expect(await source.owners == [owner, owner])
  }

  @Test(.timeLimit(.minutes(1)))
  func markedInputAndDismissalDiscardPendingResults() async throws {
    let source = HeldMentions()
    var events = await source.stream().makeAsyncIterator()
    let model = ComposerMentionsModel(source: source, owner: owner, clock: ImmediateMentionClock())
    model.update(text: "@a", selection: TextOffsets(2, 2))
    #expect(await events.next() == "a")
    model.update(text: "@a", selection: TextOffsets(2, 2), isComposing: true)
    #expect(model.query == nil)
    await source.reply("a", [try candidate("alpha")])
    model.update(text: "@b", selection: TextOffsets(2, 2))
    #expect(await events.next() == "b")
    model.cancel()
    await source.reply("b", [try candidate("beta")])
    #expect(model.query == nil)
    #expect(model.candidates.isEmpty)
  }

  @Test func noSourceOrInvalidContextDoesNotInventRemoteSuggestions() async {
    let model = ComposerMentionsModel(source: nil, owner: owner, clock: ImmediateMentionClock())
    model.update(text: "@a", selection: TextOffsets(2, 2))
    #expect(model.query?.prefix == "a")
    #expect(model.candidates.isEmpty)
    let source = HeldMentions()
    let other = ComposerMentionsModel(source: source, owner: owner, clock: ImmediateMentionClock())
    other.update(text: "a@b", selection: TextOffsets(3, 3))
    #expect(other.query == nil)
    #expect(await source.owners.isEmpty)
  }

  @Test func aCompletedHandleStaysDismissedUntilEditingOrMovingTheCaret() {
    let model = ComposerMentionsModel(source: nil, owner: owner, clock: ImmediateMentionClock())
    model.completed(text: "@reader, thanks", selection: TextOffsets(7, 7))
    model.update(text: "@reader, thanks", selection: TextOffsets(7, 7))
    #expect(model.query == nil)
    model.update(text: "@reader, thanks", selection: TextOffsets(6, 6))
    #expect(model.query?.prefix == "reade")
    model.cancel()
    model.update(text: "@reader, thanks", selection: TextOffsets(7, 7))
    #expect(model.query?.prefix == "reader")
  }

  /// A local row and a server row for the same person are one row; the local one comes first.
  @Test func localCandidatesComeFirstAndServerPeopleFollowWithoutDuplicates() throws {
    let rows = ComposerMentionsModel.merge(
      local: [try candidate("same")],
      remote: TypeaheadResults(
        context: .mention, query: "s",
        users: [
          try #require(
            TypeaheadUser(
              id: UserIdentity(userID: "same"), name: "Server Same", username: "same",
              mediaTagging: true)),
          try #require(
            TypeaheadUser(
              id: UserIdentity(userID: "new"), name: "Server New", username: "servernew",
              mediaTagging: false)),
        ],
        topics: [try #require(TypeaheadTopic(topic: "#Roost"))]))
    #expect(rows.compactMap(\.personUsername) == ["same", "servernew"])
    #expect(rows.compactMap(\.topicName) == ["#Roost"])
    // The local row wins, so the server's display name never overwrites it.
    #expect(rows.first?.personUsername == "same")
  }

  @Test func suggestionPlacementAnchorsNearCaretFlipsAboveKeyboardAndFallsBackCleanly() {
    let viewport = CGSize(width: 390, height: 340)

    // Caret in upper/middle viewport: popover anchors directly below the caret, inside viewport.
    let midCaret = CGRect(x: 42, y: 110, width: 2, height: 22)
    let below = ComposerSuggestionLayout.resolve(
      viewportSize: viewport, caretRectInViewport: midCaret, candidateCount: 3,
      isAccessibilitySize: false)
    guard case .anchored(let belowFrame, let belowEdge) = below else {
      Issue.record("Expected anchored popover below mid-body caret, got \(below)")
      return
    }
    #expect(belowEdge == .belowCaret)
    #expect(belowFrame.minY >= midCaret.maxY + ComposerSuggestionLayout.verticalGap - 0.5)
    #expect(belowFrame.maxY <= viewport.height)
    #expect(belowFrame.minX >= ComposerSuggestionLayout.horizontalInset)
    #expect(belowFrame.maxX <= viewport.width - ComposerSuggestionLayout.horizontalInset)

    // Caret near bottom of keyboard-free viewport: popover flips above the editing line.
    let lowCaret = CGRect(x: 260, y: 290, width: 2, height: 22)
    let above = ComposerSuggestionLayout.resolve(
      viewportSize: viewport, caretRectInViewport: lowCaret, candidateCount: 3,
      isAccessibilitySize: false)
    guard case .anchored(let aboveFrame, let aboveEdge) = above else {
      Issue.record("Expected anchored popover above low caret, got \(above)")
      return
    }
    #expect(aboveEdge == .aboveCaret)
    #expect(aboveFrame.maxY <= lowCaret.minY - ComposerSuggestionLayout.verticalGap + 0.5)
    #expect(aboveFrame.minY >= ComposerSuggestionLayout.verticalMargin - 0.5)
    #expect(aboveFrame.maxX <= viewport.width - ComposerSuggestionLayout.horizontalInset)

    // Accessibility sizes always use the readable inline list fallback.
    #expect(
      ComposerSuggestionLayout.resolve(
        viewportSize: viewport, caretRectInViewport: midCaret, candidateCount: 3,
        isAccessibilitySize: true) == .inlineFallback)

    // Tight viewport with insufficient room above and below falls back to inline list.
    #expect(
      ComposerSuggestionLayout.resolve(
        viewportSize: CGSize(width: 390, height: 120),
        caretRectInViewport: CGRect(x: 20, y: 50, width: 2, height: 22),
        candidateCount: 3, isAccessibilitySize: false) == .inlineFallback)

    // Off-screen or missing caret falls back to inline list.
    #expect(
      ComposerSuggestionLayout.resolve(
        viewportSize: viewport, caretRectInViewport: nil, candidateCount: 2,
        isAccessibilitySize: false) == .inlineFallback)
    #expect(
      ComposerSuggestionLayout.resolve(
        viewportSize: viewport, caretRectInViewport: CGRect(x: 20, y: 500, width: 2, height: 22),
        candidateCount: 2, isAccessibilitySize: false) == .inlineFallback)
  }
}
