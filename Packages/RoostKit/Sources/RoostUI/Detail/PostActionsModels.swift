public import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class SensitiveMediaSettingsModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var value: SensitiveMediaSettings?
  public private(set) var loading = false
  public private(set) var busy = false
  public private(set) var failed = false
  public private(set) var result: PostActionResult<SensitiveMediaSettings>?
  @ObservationIgnored private let source: (any SensitiveMediaSettingsChanging)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var automaticRead: (id: UUID, task: Task<Void, Never>)?
  @ObservationIgnored private var confirmedValue: SensitiveMediaSettings?
  @ObservationIgnored private var optimisticEnabled: Bool?
  @ObservationIgnored private var pendingSequence: UInt64?
  @ObservationIgnored private var nextSequence: UInt64 = 0
  @ObservationIgnored private var writeQueue: Task<Void, Never>?
  public func stop() { invalidate() }
  public var available: Bool { source != nil }
  public var writable: Bool {
    !isInvalidated && confirmedValue?.canAllow == true
      && confirmedValue?.displaySensitiveMedia != nil
      && confirmedValue?.adult != nil && confirmedValue?.other != nil
      && confirmedValue?.violent != nil
      && result?.outcome != .unknown && !loading && !failed
  }
  public init(source: (any SensitiveMediaSettingsChanging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    automaticRead?.task.cancel()
    automaticRead = nil
    writeQueue?.cancel()
    writeQueue = nil
    generation = UUID()
    confirmedValue = nil
    optimisticEnabled = nil
    pendingSequence = nil
    value = nil
    result = nil
    loading = false
    busy = false
    failed = false
  }
  public func settings(for owner: AccountRef) -> SensitiveMediaSettings? {
    !isInvalidated && self.owner == owner ? value : nil
  }
  /// Display reads survive view reconstruction; explicit reloads remain fresh.
  public func loadIfNeeded() async {
    guard !Task.isCancelled, !isInvalidated, owner != nil else { return }
    if let read = automaticRead {
      await read.task.value
      return
    }
    guard !loading, !busy,
      !(confirmedValue?.displaySensitiveMedia != nil && confirmedValue?.canAllow != nil
        && (confirmedValue?.canAllow == false
          || (confirmedValue?.adult != nil && confirmedValue?.other != nil
            && confirmedValue?.violent != nil))
        && !failed)
    else { return }
    let id = UUID()
    let task = Task {
      guard !Task.isCancelled, !isInvalidated, automaticRead?.id == id, !loading, !busy else {
        return
      }
      await load()
    }
    automaticRead = (id, task)
    await task.value
    if automaticRead?.id == id { automaticRead = nil }
  }
  public func load() async {
    guard !isInvalidated, let owner, let source, !busy else { return }
    let token = UUID()
    generation = token
    loading = true
    failed = false
    // The shown settings (and the media masks that follow them) stay through a refresh and a
    // failed one; writes wait for a successful read.
    defer { if generation == token { loading = false } }
    do {
      let settings = try await source.read(owner: owner)
      let pending = try await source.pending(owner: owner)
      guard !isInvalidated, generation == token, self.owner == owner, !Task.isCancelled else {
        return
      }
      confirmedValue = settings
      if let pending {
        result = .init(attempt: pending.id, outcome: .unknown, dispatched: true)
      } else if result?.outcome == .unknown {
        result = .init(outcome: .confirmed(.readBack), dispatched: true, value: settings)
      }
      republish()
    } catch {
      guard !isInvalidated, generation == token, self.owner == owner, !Task.isCancelled else {
        return
      }
      failed = true
    }
  }
  public func change(_ enabled: Bool, retryUnknown: Bool = false) async {
    guard !isInvalidated, let owner, let source, writable || (retryUnknown && !busy),
      result?.outcome != .unknown || retryUnknown
    else { return }
    let token = generation
    nextSequence += 1
    let seq = nextSequence
    if confirmedValue != nil { optimisticEnabled = enabled }
    pendingSequence = seq
    busy = true
    republish()
    let previous = writeQueue
    let task = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, !self.isInvalidated, self.generation == token, self.owner == owner else {
        return
      }
      guard self.pendingSequence == seq else { return }
      guard self.result?.outcome != .unknown || retryUnknown else { return }
      let outcome = await source.change(enabled, owner: owner)
      guard !self.isInvalidated, self.generation == token, self.owner == owner else { return }
      if Task.isCancelled {
        if outcome.dispatched {
          self.result = .init(outcome: .unknown, dispatched: true)
          self.confirmedValue = nil
          self.optimisticEnabled = nil
          self.pendingSequence = nil
          self.busy = false
          self.republish()
        } else if self.pendingSequence == seq {
          self.optimisticEnabled = nil
          self.pendingSequence = nil
          self.busy = false
          self.republish()
        }
        return
      }
      self.result = outcome
      if case .confirmed = outcome.outcome, let updated = outcome.value {
        self.confirmedValue = updated
        if self.pendingSequence == seq {
          self.optimisticEnabled = nil
          self.pendingSequence = nil
          self.busy = false
        }
      } else if outcome.outcome == .unknown {
        self.confirmedValue = nil
        self.optimisticEnabled = nil
        self.pendingSequence = nil
        self.busy = false
      } else if self.pendingSequence == seq {
        self.optimisticEnabled = nil
        self.pendingSequence = nil
        self.busy = false
      }
      self.republish()
    }
    writeQueue = task
    await task.value
  }
  private func republish() {
    if var base = confirmedValue {
      if let optimisticEnabled { base.displaySensitiveMedia = optimisticEnabled }
      value = base
    } else {
      value = nil
    }
  }
}

@MainActor @Observable public final class PostActionsModel {
  public struct MuteState: Sendable, Equatable {
    public var value: Bool?
    public var result: PostActionResult<Bool>?
    public enum Source: Sendable { case read, ack, readBack }
    public var source: Source? = nil
    var observation: PostProjectionVersion? = nil
  }
  /// Read, ACK and readback share request initiation order. Sources only label the display.
  public func muteValue(_ post: PostRowModel) -> Bool? {
    guard let conversation = post.conversation else { return post.conversationMuted }
    var state = muteState(conversation) ?? MuteState(value: nil)
    acceptRead(post, into: &state)
    return state.value
  }
  public func muteSource(_ post: PostRowModel) -> MuteState.Source? {
    guard let conversation = post.conversation else { return nil }
    var state = muteState(conversation) ?? MuteState(value: nil)
    acceptRead(post, into: &state)
    return state.source
  }
  private func install(
    _ value: Bool, source: MuteState.Source, observation: PostProjectionVersion?,
    into state: inout MuteState
  ) -> Bool {
    if let observation {
      if let installed = state.observation {
        guard installed.store == observation.store, observation.revision > installed.revision else {
          return false
        }
      }
      state.observation = observation
    } else {
      // Unordered cached/legacy fields can seed the display, but cannot replace an observation.
      guard state.observation == nil, state.value == nil else { return false }
    }
    state.value = value
    state.source = source
    return true
  }
  private func acceptRead(_ post: PostRowModel, into state: inout MuteState) {
    guard post.owner == owner, let value = post.conversationMuted else { return }
    _ = install(value, source: .read, observation: post.conversationMuteReadVersion, into: &state)
  }
  private func acceptResult(
    _ result: PostActionResult<Bool>, post: PostRowModel, into state: inout MuteState
  ) {
    acceptRead(post, into: &state)
    guard case .confirmed(let level) = result.outcome, let value = result.value else {
      state.result = result
      return
    }
    guard result.observation?.owner == owner else { return }
    let order = result.observation.map {
      PostProjectionVersion(store: $0.clock, revision: $0.sequence)
    }
    if install(value, source: level == .ack ? .ack : .readBack, observation: order, into: &state) {
      state.result = result
    }
  }
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  /// Unobserved: views read one conversation through `muteState(_:)` and `isBusy(_:)`, so a
  /// change redraws only the posts of that conversation.
  @ObservationIgnored public private(set) var mutes: [PostIdentity: MuteState] = [:] {
    didSet { muteSlots.publish(from: oldValue, to: mutes) }
  }
  @ObservationIgnored public private(set) var busy: Set<PostIdentity> = [] {
    didSet { busySlots.publish(from: oldValue, to: busy) }
  }
  @ObservationIgnored private let muteSlots = KeyedObservation<PostIdentity, MuteState>()
  @ObservationIgnored private let busySlots = KeyedObservation<PostIdentity, Bool>()
  /// `mutes[conversation]`, observed for that conversation only.
  func muteState(_ conversation: PostIdentity) -> MuteState? {
    muteSlots.value(for: conversation, current: mutes[conversation])
  }
  /// `busy.contains(conversation)`, observed for that conversation only.
  func isBusy(_ conversation: PostIdentity) -> Bool {
    busySlots.contains(conversation, current: busy.contains(conversation))
  }
  public let analytics: (any PostAnalyticsReading)?
  @ObservationIgnored private let muting: (any ConversationMuting)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var tickets: [PostIdentity: UUID] = [:]
  public func stop() { invalidate() }
  public var canMute: Bool { muting != nil }
  public init(
    muting: (any ConversationMuting)?, analytics: (any PostAnalyticsReading)?,
    owner: AccountRef? = nil
  ) {
    self.muting = muting
    self.analytics = analytics
    self.owner = owner
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    mutes = [:]
    busy = []
    tickets = [:]
  }
  public func changeMute(_ desired: Bool, post: PostRowModel, retryUnknown: Bool = false) async {
    guard !isInvalidated, let muting, owner == post.owner, post.available, !post.readOnlyHistory,
      let id = post.id, let conversation = post.conversation, !busy.contains(conversation),
      mutes[conversation]?.result?.outcome != .unknown || retryUnknown
    else { return }
    let token = generation
    let attempt = UUID()
    tickets[conversation] = attempt
    busy.insert(conversation)
    defer { if generation == token { busy.remove(conversation) } }
    // The menu shows the requested state at once; a refusal restores the earlier one.
    let previous = mutes[conversation]
    var optimistic = previous ?? MuteState(value: nil)
    optimistic.value = desired
    optimistic.source = nil
    optimistic.result = nil
    mutes[conversation] = optimistic
    let result =
      retryUnknown
      ? await muting.retry(desired, post: id, conversation: conversation, owner: post.owner)
      : await muting.change(desired, post: id, conversation: conversation, owner: post.owner)
    guard !isInvalidated, generation == token, tickets[conversation] == attempt,
      owner == post.owner
    else { return }
    // A read installed while the write was in flight stays; otherwise the shown request is
    // withdrawn before X's answer is applied.
    var state = mutes[conversation] ?? MuteState(value: nil)
    if state.source == nil {
      state.value = previous?.value
      state.source = previous?.source
    }
    if Task.isCancelled {
      if result.dispatched { state.result = .init(outcome: .unknown, dispatched: true) }
      mutes[conversation] = state
      return
    }
    acceptResult(result, post: post, into: &state)
    mutes[conversation] = state
  }
  public func restoreMute(_ post: PostRowModel) async {
    guard !isInvalidated, let muting, owner == post.owner, let conversation = post.conversation
    else { return }
    var observed = mutes[conversation] ?? MuteState(value: nil)
    acceptRead(post, into: &observed)
    // Rows restore on every appearance; an unchanged state is not written again.
    if mutes[conversation] != observed { mutes[conversation] = observed }
    guard !busy.contains(conversation) else { return }
    let token = generation
    let attempt = UUID()
    tickets[conversation] = attempt
    let result = await muting.muteState(conversation, owner: post.owner)
    guard !isInvalidated, token == generation, tickets[conversation] == attempt,
      owner == post.owner, !Task.isCancelled
    else { return }
    var value = mutes[conversation] ?? MuteState(value: nil)
    acceptRead(post, into: &value)
    if let result, value.result?.attempt != result.attempt {
      acceptResult(result, post: post, into: &value)
    }
    if mutes[conversation] != value { mutes[conversation] = value }
  }
}

@MainActor @Observable public final class PostAnalyticsModel {
  public private(set) var value: PostAnalytics?
  public private(set) var loading = false
  public private(set) var failed = false
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var active = true
  @ObservationIgnored private var shown: (post: PostIdentity, owner: AccountRef)?
  public init() {}
  public func stop() {
    active = false
    generation = UUID()
    loading = false
    value = nil
    shown = nil
    failed = false
  }
  public func load(
    _ post: PostIdentity, createdAt: Date? = nil, owner: AccountRef,
    source: any PostAnalyticsReading
  ) async {
    guard active else { return }
    let token = UUID()
    generation = token
    loading = true
    failed = false
    // Refreshing the same post keeps its numbers until the new ones arrive.
    if shown?.post != post || shown?.owner != owner {
      value = nil
      shown = nil
    }
    defer { if active && generation == token { loading = false } }
    do {
      let result = try await source.analytics(post, createdAt: createdAt, owner: owner)
      guard active, generation == token, !Task.isCancelled else { return }
      value = result
      shown = (post, owner)
    } catch {
      guard active, generation == token, !Task.isCancelled else { return }
      failed = true
    }
  }
}

/// One position's feedback state as `TimelineFeedbackModel` last wrote it.
@MainActor @Observable private final class TimelineFeedbackSlot {
  var state: FeedbackState?
  var busy: Bool
  init(state: FeedbackState?, busy: Bool) {
    self.state = state
    self.busy = busy
  }
}

@MainActor @Observable public final class TimelineFeedbackModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var states: [FeedbackPosition: FeedbackState] = [:] {
    didSet {
      untrackedStates = states
      for key in Set(oldValue.keys).union(states.keys) where oldValue[key] != states[key] {
        slots[key]?.state = states[key]
      }
    }
  }
  public private(set) var busy: Set<FeedbackPosition> = [] {
    didSet {
      untrackedBusy = busy
      for key in oldValue.symmetricDifference(busy) { slots[key]?.busy = busy.contains(key) }
    }
  }
  /// The same values, read when a slot is made inside a view body without observing them all.
  @ObservationIgnored private var untrackedStates: [FeedbackPosition: FeedbackState] = [:]
  @ObservationIgnored private var untrackedBusy: Set<FeedbackPosition> = []
  /// One observable copy per position a view asked about. Every restore writes `states`; a post
  /// that reads only its own slot is not redrawn for another post's feedback.
  @ObservationIgnored private var slots: [FeedbackPosition: TimelineFeedbackSlot] = [:]
  private func slot(_ position: FeedbackPosition) -> TimelineFeedbackSlot {
    if let slot = slots[position] { return slot }
    let slot = TimelineFeedbackSlot(
      state: untrackedStates[position], busy: untrackedBusy.contains(position))
    slots[position] = slot
    return slot
  }
  /// `states[position]`, observed for this position only.
  func state(at position: FeedbackPosition) -> FeedbackState? { slot(position).state }
  /// `busy.contains(position)`, observed for this position only.
  func isBusy(_ position: FeedbackPosition) -> Bool { slot(position).busy }
  @ObservationIgnored private let source: (any TimelineFeedbackServing)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var tickets: [FeedbackPosition: UUID] = [:]
  public func stop() { invalidate() }
  public var available: Bool { source != nil }
  public init(source: (any TimelineFeedbackServing)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    states = [:]
    busy = []
    tickets = [:]
    // The model takes no more writes; views asking again get fresh, empty slots.
    slots = [:]
  }
  public func perform(
    _ position: FeedbackPosition, key: String? = nil, undo: Bool = false, retryUnknown: Bool = false
  ) async {
    guard !isInvalidated, let source, position.binding.account == owner, !busy.contains(position)
    else { return }
    let token = generation
    let attempt = UUID()
    tickets[position] = attempt
    busy.insert(position)
    defer { if generation == token { busy.remove(position) } }
    let result = await source.perform(position, key: key, undo: undo, retryUnknown: retryUnknown)
    guard !isInvalidated, token == generation, tickets[position] == attempt,
      owner == position.binding.account
    else { return }
    if Task.isCancelled {
      if let result, result.result?.outcome == .unknown { states[position] = result }
      return
    }
    states[position] = result
    if let result {
      for key in Array(states.keys)
      where key != position
        && key.binding.account == position.binding.account
        && key.binding.query == position.binding.query
        && key.generation == position.generation
        && key.entryID == position.entryID && key.childID == position.childID
        && states[key]?.tree == result.tree
      {
        states[key]?.stack = result.stack
        states[key]?.result = result.result
        states[key]?.uncertain = result.uncertain
      }
    }
  }
  public func orphaned(query: QueryIdentity, generation: UInt64?, entries: Set<String>)
    -> [FeedbackState]
  {
    states.values.filter {
      $0.position.binding.account == owner && $0.position.binding.query == query
        && ($0.position.generation != generation || !entries.contains($0.position.entryID)
          || $0.position.childID != nil)
        && (!$0.stack.isEmpty || $0.uncertain || $0.restored == false)
    }.sorted { $0.position.entryID < $1.position.entryID }
  }
  public func orphaned(query: QueryIdentity, generation: UInt64?, entries: [TimelineEntry])
    -> [FeedbackState]
  {
    // Usually no feedback is waiting at all; then the page's entries need not be indexed.
    guard
      states.values.contains(where: {
        $0.position.binding.account == owner && $0.position.binding.query == query
          && (!$0.stack.isEmpty || $0.uncertain || $0.restored == false)
      })
    else { return [] }
    return orphaned(
      query: query, generation: generation, entries: Set(entries.map { $0.id.entryID })
    )
    .filter { value in
      guard value.position.generation == generation,
        let entry = entries.first(where: { $0.id.entryID == value.position.entryID })
      else { return true }
      guard let child = value.position.childID, case .module(let children) = entry.content
      else { return value.position.childID != nil }
      return !children.contains { $0.id == child }
    }
  }
  /// Whether a row at `position` has anything to restore. Most rows were never touched; asking
  /// the service for them would copy the page snapshot and redraw the row with an empty state.
  func needsRestore(_ position: FeedbackPosition) -> Bool {
    guard !isInvalidated, let source, owner == position.binding.account else { return false }
    return untrackedStates[position] != nil || source.mayHaveState(position)
  }
  public func restore(_ position: FeedbackPosition) async {
    guard !isInvalidated, let source, owner == position.binding.account, !busy.contains(position)
    else { return }
    let token = generation
    let attempt = UUID()
    tickets[position] = attempt
    let result = await source.state(position)
    guard !isInvalidated, generation == token, tickets[position] == attempt,
      owner == position.binding.account, !Task.isCancelled, states[position] != result
    else { return }
    states[position] = result
  }
}
