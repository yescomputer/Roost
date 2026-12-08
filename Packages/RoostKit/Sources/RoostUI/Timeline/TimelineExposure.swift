import Foundation
import Observation
import RoostDomain
import RoostIdentity

@MainActor @Observable
final class TimelineExposure {
  private(set) var failed = false
  @ObservationIgnored private let owner: AccountRef
  @ObservationIgnored private var tracker: ExposureTracker
  @ObservationIgnored private var active = true
  @ObservationIgnored private var finished = false
  @ObservationIgnored private var visible: [UUID: OccurrenceIdentity] = [:]
  @ObservationIgnored private var tokens: [UUID: PresentationToken] = [:]
  @ObservationIgnored private var timers: [UUID: Task<Void, Never>] = [:]
  private enum Work: Sendable {
    case began(UUID, Date)
    case observed(SeenObservation, ReadingHistoryContent?)
    case ended(UUID)
    case statuses([PostIdentity: ReadingHistoryStatus])
    case flush
  }
  @ObservationIgnored private var contents: [PostIdentity: ReadingHistoryContent] = [:]
  @ObservationIgnored private let output: AsyncStream<Work>.Continuation
  @ObservationIgnored private var writer: Task<Void, Never>?
  init(owner: AccountRef, store: any SeenStoring, minimumDuration: Duration = .seconds(1)) {
    self.owner = owner
    tracker = ExposureTracker(minimumVisibleDuration: minimumDuration)
    let pair = AsyncStream<Work>.makeStream()
    output = pair.continuation
    writer = Task { @MainActor [weak self, store] in
      let history = store.readingHistoryStore
      // Start times stay in memory; the batch transaction checks them against the history
      // policy only for exposures that reached the visibility threshold.
      var starts: [UUID: Date] = [:]
      var pending: [SeenHistoryObservation] = []
      var flushTimer: Task<Void, Never>?
      @MainActor func flush() async throws {
        flushTimer?.cancel()
        flushTimer = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        _ = try await store.observe(batch)
      }
      for await work in pair.stream {
        do {
          switch work {
          case .began(let id, let startedAt):
            starts[id] = startedAt
          case .observed(let observation, let content):
            pending.append(
              SeenHistoryObservation(
                event: observation, content: content, startedAt: starts[observation.id]))
            if pending.count >= 32 {
              try await flush()
            } else if flushTimer == nil {
              flushTimer = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                pair.continuation.yield(.flush)
              }
            }
          case .ended(let id): starts.removeValue(forKey: id)
          case .statuses(let states):
            do { try await flush() } catch SeenError.superseded {
              throw SeenError.superseded
            } catch ReadingHistoryError.superseded {
              throw ReadingHistoryError.superseded
            } catch { self?.failed = true }
            try await history.updateStatuses(states, owner: owner)
          case .flush: try await flush()
          }
        } catch SeenError.superseded {
          continue
        } catch ReadingHistoryError.superseded {
          continue
        } catch { self?.failed = true }
      }
      do { try await flush() } catch SeenError.superseded {
      } catch ReadingHistoryError.superseded {
      } catch { self?.failed = true }
    }
  }
  func update(_ snapshot: TimelineExposureSnapshot) {
    contents = snapshot.contents
    if !snapshot.statuses.isEmpty { output.yield(.statuses(snapshot.statuses)) }
  }
  deinit {
    for timer in timers.values { timer.cancel() }
    output.finish()
  }
  func visibility(_ isVisible: Bool, slot: UUID, occurrence: OccurrenceIdentity) {
    guard !finished, occurrence.entry.query.account == owner.id else { return }
    if !isVisible {
      end(slot: slot, occurrence: occurrence)
      return
    }
    visible[slot] = occurrence
    guard active else { return }
    guard let binding = try? tracker.bind(slotID: slot, owner: owner, occurrence: occurrence) else {
      return
    }
    process(binding.events)
    tokens[slot] = binding.token
    process(tracker.visibility(true, token: binding.token))
  }
  func end(slot: UUID, occurrence: OccurrenceIdentity) {
    guard visible[slot] == occurrence else { return }
    visible.removeValue(forKey: slot)
    if let token = tokens.removeValue(forKey: slot) { process(tracker.unbind(token)) }
  }
  func setActive(_ value: Bool) {
    guard !finished, active != value else { return }
    active = value
    if !value {
      process(tracker.endAll())
      tokens.removeAll()
      output.yield(.flush)
    } else {
      for (slot, occurrence) in visible { visibility(true, slot: slot, occurrence: occurrence) }
    }
  }
  @discardableResult
  func finish() -> Task<Void, Never>? {
    guard !finished else { return nil }
    finished = true
    process(tracker.endAll())
    visible.removeAll()
    tokens.removeAll()
    output.finish()
    let task = writer
    writer = nil
    return task
  }
  private func process(_ events: [ExposureEvent]) {
    for event in events {
      switch event {
      case .began(let token, let episode):
        output.yield(.began(episode, Date()))
        timers[token.slotID]?.cancel()
        let delay = tracker.minimumVisibleDuration
        timers[token.slotID] = Task { @MainActor [weak self] in
          do { try await Task.sleep(for: delay) } catch { return }
          guard let self, self.tokens[token.slotID] == token else { return }
          self.timers.removeValue(forKey: token.slotID)
          self.process(self.tracker.tick(token: token))
        }
      case .observed(let observation):
        output.yield(.observed(observation, contents[observation.occurrence.post]))
      case .ended(let token, let episode, _):
        timers.removeValue(forKey: token.slotID)?.cancel()
        output.yield(.ended(episode))
      }
    }
  }
}
