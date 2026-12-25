import Foundation
import RoostContracts
public import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization

/// The caller supplies an appearance and a server key, never an arbitrary URL or token.
/// Only the currently bound, freshly normalized For you entry can grant a first write.
public actor LiveTimelineFeedback: TimelineFeedbackServing {
  let sender: LiveRequestSender
  let store: TimelineStore
  private struct AppearanceKey: Hashable, Sendable {
    let account: AccountRef
    let query: QueryIdentity
    let generation: UInt64
    let entryID: String
    let childID: String?
    let tree: TimelineFeedback
  }
  private struct Saved {
    var state: FeedbackState
    let entry: TimelineEntry
    let previous: String?
    let next: String?
    var uncertain: (key: String, undo: Bool)?
  }
  /// The appearance of a position: what `sameAppearance` compares.
  private struct AppearanceID: Hashable, Sendable {
    let account: AccountRef
    let query: QueryIdentity
    let generation: UInt64
    let entryID: String
    let childID: String?
    init(_ position: FeedbackPosition) {
      account = position.binding.account
      query = position.binding.query
      generation = position.generation
      entryID = position.entryID
      childID = position.childID
    }
  }
  private let mutations = GuardedMutationExecutor<AppearanceKey, Bool>()
  private var saved: [FeedbackPosition: Saved] = [:]
  /// Appearances that took a feedback write. Rows elsewhere need no snapshot to restore.
  private let touched = Mutex<Set<AppearanceID>>([])
  public init(context: LiveRequestContext, store: TimelineStore) {
    sender = context.sender
    self.store = store
  }
  private func appearanceKey(_ position: FeedbackPosition, tree: TimelineFeedback) -> AppearanceKey
  {
    AppearanceKey(
      account: position.binding.account, query: position.binding.query,
      generation: position.generation, entryID: position.entryID, childID: position.childID,
      tree: tree)
  }
  private func sameAppearance(_ a: FeedbackPosition, _ b: FeedbackPosition) -> Bool {
    a.binding.account == b.binding.account && a.binding.query == b.binding.query
      && a.generation == b.generation && a.entryID == b.entryID && a.childID == b.childID
  }
  private func install(_ value: Saved, at position: FeedbackPosition) {
    saved[position] = value
    _ = touched.withLock { $0.insert(AppearanceID(position)) }
    for key in Array(saved.keys) where key != position && sameAppearance(key, position) {
      guard var other = saved[key], other.state.tree == value.state.tree else { continue }
      other.state.stack = value.state.stack
      other.state.result = value.state.result
      other.state.uncertain = value.state.uncertain
      other.state.lastConfirmation = value.state.lastConfirmation
      // A restoration is binding-local. Sharing an ACK cannot certify another page's rows.
      other.state.restored = nil
      other.uncertain = value.uncertain
      saved[key] = other
    }
  }
  private func prepare(_ position: FeedbackPosition) async throws {
    guard saved[position] == nil else { return }
    let snapshot = try await store.snapshot(position.binding)
    guard snapshot.state.generation == position.generation,
      let index = snapshot.state.entries.firstIndex(where: { $0.id.entryID == position.entryID })
    else { throw PostManagementError.unavailable }
    let entry = snapshot.state.entries[index]
    let tree: TimelineFeedback?
    if let child = position.childID, case .module(let items) = entry.content {
      tree = items.first { $0.id == child }?.feedback
    } else {
      tree = position.childID == nil ? entry.feedback : nil
    }
    guard let tree else { throw PostManagementError.unavailable }
    var state = FeedbackState(position: position, tree: tree, stack: [], result: nil)
    let content: TimelineItemContent?
    switch entry.content {
    case .item(let item): content = item
    case .module(let children): content = children.first { $0.id == position.childID }?.content
    }
    if case .post(.present(let id), _) = content { state.subject = id }
    let shared = saved.first { sameAppearance($0.key, position) && $0.value.state.tree == tree }?
      .value
    if let shared {
      state.stack = shared.state.stack
      state.result = shared.state.result
      state.uncertain = shared.state.uncertain
    }
    saved[position] = Saved(
      state: state, entry: entry,
      previous: index > 0 ? snapshot.state.entries[index - 1].id.entryID : nil,
      next: index + 1 < snapshot.state.entries.count
        ? snapshot.state.entries[index + 1].id.entryID : nil,
      uncertain: shared?.uncertain)
  }
  public nonisolated func mayHaveState(_ position: FeedbackPosition) -> Bool {
    touched.withLock { $0.contains(AppearanceID(position)) }
  }
  public func state(_ position: FeedbackPosition) async -> FeedbackState? {
    do {
      try await prepare(position)
      return saved[position]?.state
    } catch { return nil }
  }
  public func perform(
    _ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool = false
  )
    async -> FeedbackState?
  {
    if let existing = saved[position],
      mutations.isRunning(appearanceKey(position, tree: existing.state.tree))
    {
      return existing.state
    }
    do {
      let owner = position.binding.account
      guard position.binding.query.timeline == .home, position.binding.query.sort == "ranked",
        position.binding.query.account == owner.id,
        let browser = await sender.service.browserProfile(for: owner)
      else { throw PostManagementError.unavailable }
      try await prepare(position)
      guard var value = saved[position] else { return nil }
      let appearance = appearanceKey(position, tree: value.state.tree)
      guard !mutations.isRunning(appearance) else { return value.state }
      let actionKey: String
      let undoing: Bool
      if let uncertain = value.uncertain {
        guard retryUnknown else { return value.state }
        actionKey = uncertain.key
        undoing = uncertain.undo
      } else if undo {
        guard let current = value.state.current, current.hasUndo else { return value.state }
        actionKey = current.id
        undoing = true
      } else {
        guard let key, value.state.choices.contains(where: { $0.id == key }) else {
          return value.state
        }
        actionKey = key
        undoing = false
      }
      guard let action = value.state.tree.actions[actionKey],
        let record = EndpointRegistry.bundled.reviewed(.rweb070Web1),
        let base = record.baseURL
      else { throw PostManagementError.unavailable }
      let endpoint = try record.writeEndpoint(
        url: base, browser: browser, graphQL: false,
        maximumBytes: 1024 * 1024, timeout: "timeline-feedback")
      var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
      components?.percentEncodedQuery = action.percentEncodedQuery
      guard let url = components?.url else { throw PostManagementError.unavailable }
      let body = FormEncoder.encode([
        FormField("feedback_type", action.type), FormField("undo", undoing ? "true" : "false"),
      ])
      let originalEntry = value.entry
      _ = await mutations.execute(
        key: appearance, owner: owner, observations: sender.observations,
        allowRetryUnknown: retryUnknown
      ) { dispatch in
        do {
          try await sender.send(
            endpoint, bearer: .webClient, transactionIDs: record.transactionID == .required,
            owner: owner, browser: browser, scope: .background,
            challengePolicy: .stopWithoutReplay,
            beforeSend: { [store] in
              // Undo remains valid when the page was refreshed/closed; it undoes this exact
              // old server action, but the UI below cannot resurrect that expired page.
              if !undoing {
                let current = try await store.snapshot(position.binding)
                guard current.state.generation == position.generation,
                  current.state.entries.contains(where: {
                    $0.id == originalEntry.id && $0.content == originalEntry.content
                      && $0.feedback == originalEntry.feedback
                  })
                else { throw OwnershipError.superseded }
              }
            }, wasDispatched: { dispatch.mark() }, record: { _, _ in },
            build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
            decode: { envelope in
              guard envelope.error.transportStatus == 200, let data = envelope.data else {
                throw PostActionDecodeError.incomplete
              }
              try PostActionAcknowledgement.feedback(data)
            })
          if undoing { value.state.stack.removeLast() } else { value.state.stack.append(actionKey) }
          value.state.lastConfirmation = action.confirmation
          value.uncertain = nil
          value.state.uncertain = false
          let confirmed = PostActionResult(
            outcome: .confirmed(.ack), dispatched: true, value: !value.state.stack.isEmpty)
          value.state.result = confirmed
          value.state.restored = nil
          install(value, at: position)
          if undoing, value.state.stack.isEmpty {
            // Each saved appearance has its own generation and anchors. Restore/check every
            // bound window independently; never copy one window's restored=true to another.
            let appearances = saved.keys.filter { sameAppearance($0, position) }
            for appearance in appearances {
              guard let original = saved[appearance], original.state.tree == value.state.tree else {
                continue
              }
              let restored: Bool
              do {
                restored = try await store.restoreFeedbackEntry(
                  original.entry,
                  binding: appearance.binding, generation: appearance.generation,
                  previous: original.previous, next: original.next, childID: appearance.childID)
              } catch { restored = false }
              saved[appearance]?.state.restored = restored
            }
          }
          return confirmed
        } catch {
          let failed: PostActionResult<Bool> = dispatch.failure(error)
          value.state.result = failed
          if failed.outcome == .unknown { value.uncertain = (actionKey, undoing) }
          value.state.uncertain = value.uncertain != nil
          install(value, at: position)
          return failed
        }
      }
      return saved[position]?.state
    } catch {
      guard var value = saved[position] else { return nil }
      value.state.result = PostActionDispatch().failure(error)
      install(value, at: position)
      return value.state
    }
  }
}
