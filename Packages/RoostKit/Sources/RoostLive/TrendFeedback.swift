public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// Preference signals have a session barrier, not a durable publication receipt. Only an
/// explicit retry can repeat an uncertain signal. An ordinary read never clears that barrier.
/// A signal is sent with the `feedback_metadata` captured when its menu was shown; nothing
/// refreshes Explore before or while sending it.
public actor LiveTrendFeedback: TrendFeedbackServing {
  private static let feedbackEndpointIDs: [EndpointID] = [
    .rweb096Web1, .rweb096Web2, .rweb096Web3, .rweb096Web4, .rweb096Web5, .rweb096Web6,
  ]
  public nonisolated var available: Bool {
    Self.feedbackEndpointIDs.allSatisfy {
      EndpointRegistry.bundled.reviewed($0) != nil
    }
  }
  private struct Key: Sendable, Hashable {
    let owner: AccountRef
    let identity: ExploreTrend.Identity
  }
  private struct Appearance: Sendable {
    let entry: TimelineEntry
    let previous: String?
    let next: String?
  }
  private struct Saved: Sendable {
    var state: TrendFeedbackState
    var appearances: [FeedbackPosition: Appearance]
  }
  private let sender: LiveRequestSender
  private let store: TimelineStore
  private let mutations = GuardedMutationExecutor<Key, Bool>()
  private var saved: [Key: Saved] = [:]
  private var tokens: [UUID: Key] = [:]
  private var retained: Set<AccountRef>?
  public init(context: LiveRequestContext, store: TimelineStore) {
    sender = context.sender
    self.store = store
  }
  public func retain(_ owners: Set<AccountRef>) {
    retained = owners
    mutations.retain { owners.contains($0.owner) }
    saved = saved.filter { owners.contains($0.key.owner) }
    tokens = tokens.filter { owners.contains($0.value.owner) }
  }
  public func prepare(_ position: FeedbackPosition) async -> TrendFeedbackState? {
    guard available else { return nil }
    do {
      let (initial, _) = try await current(position)
      let key = Key(owner: position.binding.account, identity: initial.identity)
      if let existing = saved[key], mutations.isRunning(key) { return existing.state }
      if let existing = saved[key], existing.state.result?.outcome == .unknown {
        return existing.state
      }
      let (canonical, trend, appearance) = try await menu(position, identity: initial.identity)
      guard let menu = trend.feedback, retained?.contains(key.owner) != false else { return nil }
      if var old = saved[key] {
        if old.state.retired, old.state.position.generation != canonical.generation,
          !mutations.isRunning(key)
        {
          tokens[old.state.id] = nil
          saved[key] = nil
        } else {
          if old.appearances.count < 32 || old.appearances[canonical] != nil {
            old.appearances[canonical] = appearance
          }
          if !mutations.isRunning(key), !old.state.hidden, !old.state.retired {
            old.state.menu = menu
            old.state.position = canonical
          }
          saved[key] = old
          return old.state
        }
      }
      // Pending/unknown signals are retained; only retired entries may be reclaimed.
      if saved.count >= 256 {
        for candidate in Array(saved.keys) where saved[candidate]?.state.retired == true {
          if let token = saved[candidate]?.state.id { tokens[token] = nil }
          saved[candidate] = nil
        }
      }
      guard saved.count < 256 else { return nil }
      let state = TrendFeedbackState(
        id: UUID(), owner: key.owner, identity: trend.identity, position: canonical, menu: menu)
      saved[key] = Saved(state: state, appearances: [canonical: appearance])
      tokens[state.id] = key
      return state
    } catch { return nil }
  }
  public func submit(_ id: UUID, key: String, owner: AccountRef) async -> TrendFeedbackState? {
    await perform(id, choice: key, undo: false, explicitRetry: false, owner: owner)
  }
  public func undo(_ id: UUID, owner: AccountRef) async -> TrendFeedbackState? {
    await perform(id, choice: nil, undo: true, explicitRetry: false, owner: owner)
  }
  public func retry(_ id: UUID, owner: AccountRef) async -> TrendFeedbackState? {
    await perform(id, choice: nil, undo: false, explicitRetry: true, owner: owner)
  }
  private func perform(
    _ id: UUID, choice: String?, undo: Bool, explicitRetry: Bool, owner: AccountRef
  ) async -> TrendFeedbackState? {
    guard let key = tokens[id], key.owner == owner, retained?.contains(owner) != false,
      var value = saved[key], value.state.id == id, !value.state.retired
    else { return nil }
    guard !mutations.isRunning(key) else { return value.state }
    let uncertain = value.state.result?.outcome == .unknown
    if uncertain, !explicitRetry { return value.state }
    if explicitRetry, !uncertain { return value.state }
    let undoing = uncertain ? value.state.undoing : undo
    if undoing, !value.state.hidden { return value.state }
    if !undoing, value.state.hidden { return value.state }
    let selected = uncertain ? value.state.selectedKey : undoing ? value.state.selectedKey : choice
    guard let selected, let action = value.state.menu.choices.first(where: { $0.id == selected })
    else {
      return value.state
    }
    _ = await mutations.execute(
      key: key, owner: owner, observations: sender.observations,
      allowRetryUnknown: explicitRetry
    ) { dispatch in
      var captured: SessionRequest?
      var acknowledged = false
      do {
        guard let browser = await sender.service.browserProfile(for: owner) else {
          throw ExploreError.unavailable
        }
        let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
        captured = lease
        let endpointID = try requireEndpointID(action.kind)
        guard let record = EndpointRegistry.bundled.reviewed(endpointID),
          let url = record.baseURL
        else { throw ExploreError.unavailable }
        let fields = try record.variables(adding: [
          "feedback_type": .string(action.type),
          "feedback_metadata": .string(value.state.menu.metadata),
          "undo": .string(undoing ? "true" : "false"),
        ])
        let body = FormEncoder.encode(
          try fields.sorted { $0.key < $1.key }.map {
            guard let value = $0.value.stringValue else { throw ExploreError.malformed }
            return FormField($0.key, value)
          })
        let endpoint = try record.writeEndpoint(
          url: url, browser: browser, graphQL: false, maximumBytes: 1024 * 1024,
          timeout: "trend-feedback")
        try await sender.send(
          endpoint, bearer: .webClient, transactionIDs: true, owner: owner, browser: browser,
          scope: .background,
          challengePolicy: .stopWithoutReplay,
          beforeSend: { try await self.sender.service.validateRequest(lease) },
          wasDispatched: { dispatch.mark() }, record: { _, _ in },
          build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
          decode: { envelope in
            guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
              envelope.error.decodeIssues.isEmpty, let data = envelope.data
            else { throw RequestFailure.envelope(envelope.error) }
            try TrendFeedbackAcknowledgement.decode(data)
          })
        acknowledged = true
        try await sender.service.validateRequest(lease)
        try Task.checkCancellation()
        value.state.selectedKey = action.id
        value.state.undoing = undoing
        value.state.hidden = !undoing
        value.state.retired = undoing
        let confirmed = PostActionResult(
          outcome: .confirmed(.ack), dispatched: true, value: !undoing)
        value.state.result = confirmed
        value.state.restored = nil
        if undoing {
          var restored = true
          let appearances = (saved[key]?.appearances ?? [:]).merging(value.appearances) { _, new in
            new
          }
          for (position, original) in appearances {
            do {
              let didRestore = try await store.restoreFeedbackEntry(
                original.entry, binding: position.binding, generation: position.generation,
                previous: original.previous, next: original.next, childID: position.childID)
              restored = restored && didRestore
            } catch { restored = false }
          }
          value.state.restored = restored
        }
        await sender.service.finishRequest(lease)
        return confirmed
      } catch {
        var valid = true
        if let captured {
          do { try await sender.service.validateRequest(captured) } catch { valid = false }
          await sender.service.finishRequest(captured)
        }
        let failed: PostActionResult<Bool> = dispatch.failure(
          valid ? error : OwnershipError.superseded, acknowledged: acknowledged)
        // A failed explicit retry does not settle the earlier possibly accepted signal.
        // Keep its barrier until an ACK actually settles this intent.
        if !uncertain { value.state.result = failed }
        value.state.selectedKey = action.id
        value.state.undoing = undoing
        return failed
      }
    }
    guard retained?.contains(owner) != false, saved[key]?.state.id == id else { return value.state }
    value.appearances.merge(saved[key]?.appearances ?? [:]) { _, existing in existing }
    saved[key] = value
    return value.state
  }
  private func requireEndpointID(_ kind: TrendFeedbackKind) throws -> EndpointID {
    guard let index = TrendFeedbackKind.allCases.firstIndex(of: kind),
      Self.feedbackEndpointIDs.indices.contains(index)
    else {
      throw ExploreError.unavailable
    }
    return Self.feedbackEndpointIDs[index]
  }
  private func current(_ position: FeedbackPosition) async throws -> (ExploreTrend, Appearance) {
    guard [.explore, .exploreSegment, .newsStory].contains(position.binding.query.timeline),
      position.binding.query.account == position.binding.account.id
    else { throw ExploreError.staleTarget }
    let snapshot = try await store.snapshot(position.binding)
    guard snapshot.state.generation == position.generation,
      let index = snapshot.state.entries.firstIndex(where: { $0.id.entryID == position.entryID })
    else { throw OwnershipError.superseded }
    let entry = snapshot.state.entries[index]
    let content: TimelineItemContent?
    if let child = position.childID, case .module(let items) = entry.content {
      content = items.first { $0.id == child }?.content
    } else if position.childID == nil, case .item(let item) = entry.content {
      content = item
    } else {
      content = nil
    }
    guard case .trend(let trend) = content else { throw ExploreError.staleTarget }
    return (
      trend,
      Appearance(
        entry: entry,
        previous: index > 0 ? snapshot.state.entries[index - 1].id.entryID : nil,
        next: index + 1 < snapshot.state.entries.count
          ? snapshot.state.entries[index + 1].id.entryID : nil)
    )
  }
  /// The trend where the page now shows it. A newer page generation is searched by identity
  /// instead of being refreshed.
  private func menu(_ position: FeedbackPosition, identity: ExploreTrend.Identity) async throws -> (
    FeedbackPosition, ExploreTrend, Appearance
  ) {
    if let (trend, appearance) = try? await current(position) {
      return (position, trend, appearance)
    }
    let snapshot = try await store.snapshot(position.binding)
    let canonical = try locate(identity, snapshot: snapshot)
    let (current, original) = try await self.current(canonical)
    return (canonical, current, original)
  }
  private func locate(_ identity: ExploreTrend.Identity, snapshot: TimelineSnapshot) throws
    -> FeedbackPosition
  {
    for entry in snapshot.state.entries {
      switch entry.content {
      case .item(.trend(let trend)) where trend.identity == identity:
        return FeedbackPosition(
          binding: snapshot.binding, generation: snapshot.state.generation,
          entryID: entry.id.entryID)
      case .module(let items):
        for item in items {
          if case .trend(let trend) = item.content, trend.identity == identity {
            return FeedbackPosition(
              binding: snapshot.binding, generation: snapshot.state.generation,
              entryID: entry.id.entryID, childID: item.id)
          }
        }
      default: break
      }
    }
    throw ExploreError.staleTarget
  }
}
