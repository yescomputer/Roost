public import Foundation
public import RoostIdentity

/// Content-and-occurrence exposure observation. Ties seen tracking to an explicit `OccurrenceIdentity`
/// rather than only a post ID so repeated appearances across feeds remain distinguishable.
public struct SeenObservation: Sendable, Equatable, Codable {
  public let id: UUID
  public let owner: AccountRef
  public let occurrence: OccurrenceIdentity
  public let observedAt: Date
  public init(
    id: UUID = UUID(), owner: AccountRef, occurrence: OccurrenceIdentity, observedAt: Date
  ) {
    self.id = id
    self.owner = owner
    self.occurrence = occurrence
    self.observedAt = observedAt
  }
}
public struct PresentationToken: Sendable, Hashable {
  public let id: UUID
  public let slotID: UUID
  public let owner: AccountRef
  public let occurrence: OccurrenceIdentity
}
public enum ExposureEvent: Sendable, Equatable {
  case began(PresentationToken, episode: UUID)
  case observed(SeenObservation)
  case ended(PresentationToken, episode: UUID, duration: Duration)
}
public struct ExposureBinding: Sendable {
  public let token: PresentationToken
  public let events: [ExposureEvent]
}

/// A synchronous state machine owned by the presentation executor. It never treats binding as viewing.
public struct ExposureTracker: Sendable {
  private struct Episode: Sendable {
    let id: UUID
    let started: ContinuousClock.Instant
    var recorded = false
  }
  private struct Slot: Sendable {
    let token: PresentationToken
    var episode: Episode?
  }
  public let minimumVisibleDuration: Duration
  private var slots: [UUID: Slot] = [:]
  public init(minimumVisibleDuration: Duration = .seconds(1)) {
    self.minimumVisibleDuration = max(.zero, minimumVisibleDuration)
  }
  public mutating func bind(
    slotID: UUID, owner: AccountRef, occurrence: OccurrenceIdentity,
    now: ContinuousClock.Instant = .now, observedAt: Date = Date()
  ) throws -> ExposureBinding {
    guard occurrence.entry.query.account == owner.id else { throw OwnershipError.superseded }
    if let slot = slots[slotID], slot.token.owner == owner, slot.token.occurrence == occurrence {
      return ExposureBinding(token: slot.token, events: [])
    }
    let events = slots[slotID].map { end($0, now: now, observedAt: observedAt) } ?? []
    let token = PresentationToken(id: UUID(), slotID: slotID, owner: owner, occurrence: occurrence)
    slots[slotID] = Slot(token: token)
    return ExposureBinding(token: token, events: events)
  }
  public mutating func visibility(
    _ visible: Bool, token: PresentationToken,
    now: ContinuousClock.Instant = .now, observedAt: Date = Date()
  ) -> [ExposureEvent] {
    guard var slot = slots[token.slotID], slot.token == token else { return [] }
    if visible {
      guard slot.episode == nil else { return tick(token: token, now: now, observedAt: observedAt) }
      let episode = Episode(id: UUID(), started: now)
      slot.episode = episode
      slots[token.slotID] = slot
      return [.began(token, episode: episode.id)]
        + tick(token: token, now: now, observedAt: observedAt)
    }
    let events = end(slot, now: now, observedAt: observedAt)
    slot.episode = nil
    slots[token.slotID] = slot
    return events
  }
  public mutating func tick(
    token: PresentationToken, now: ContinuousClock.Instant = .now, observedAt: Date = Date()
  ) -> [ExposureEvent] {
    guard var slot = slots[token.slotID], slot.token == token, var episode = slot.episode,
      !episode.recorded, episode.started.duration(to: now) >= minimumVisibleDuration
    else { return [] }
    episode.recorded = true
    slot.episode = episode
    slots[token.slotID] = slot
    return [.observed(observation(slot.token, episode: episode, at: observedAt))]
  }
  public mutating func unbind(
    _ token: PresentationToken, now: ContinuousClock.Instant = .now, observedAt: Date = Date()
  ) -> [ExposureEvent] {
    guard let slot = slots[token.slotID], slot.token == token else { return [] }
    slots.removeValue(forKey: token.slotID)
    return end(slot, now: now, observedAt: observedAt)
  }
  public mutating func endAll(
    now: ContinuousClock.Instant = .now, observedAt: Date = Date()
  ) -> [ExposureEvent] {
    let events = slots.values.sorted { $0.token.slotID.uuidString < $1.token.slotID.uuidString }
      .flatMap { end($0, now: now, observedAt: observedAt) }
    slots.removeAll()
    return events
  }
  private func end(_ slot: Slot, now: ContinuousClock.Instant, observedAt: Date) -> [ExposureEvent]
  {
    guard let episode = slot.episode else { return [] }
    let duration = max(.zero, episode.started.duration(to: now))
    var events: [ExposureEvent] = []
    if !episode.recorded, duration >= minimumVisibleDuration {
      events.append(.observed(observation(slot.token, episode: episode, at: observedAt)))
    }
    events.append(.ended(slot.token, episode: episode.id, duration: duration))
    return events
  }
  private func observation(_ token: PresentationToken, episode: Episode, at date: Date)
    -> SeenObservation
  {
    SeenObservation(
      id: episode.id, owner: token.owner, occurrence: token.occurrence, observedAt: date)
  }
}
