import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostText

/// One editor shares counts between actions and the visible counters. Only a long segment
/// needs observable state. Its completion wakes the matching counter and eligibility check.
@MainActor @Observable final class UnsentEditorMetrics: LazyStateInitializable {
  nonisolated static let maximumThreadPartCount = 24
  nonisolated static let asynchronousUTF8Threshold = ComposerTextCounting.synchronousByteLimit

  nonisolated enum MeasurementTarget: Hashable, Sendable {
    case root
    case threadPart(UUID)
  }

  nonisolated struct MeasurementSegment: Equatable, Sendable {
    let target: MeasurementTarget
    let text: String
  }

  nonisolated struct AsynchronousMeasurementTaskID: Equatable, Sendable {
    let sessionID: UUID
    let segments: [MeasurementSegment]
  }

  private struct Entry {
    let text: String
    let remaining: Int
  }

  @ObservationIgnored private let measureRemaining: (String) -> Int
  @ObservationIgnored private let measureRemainingOffMain: @Sendable (String) async -> Int
  @ObservationIgnored private var entries: [MeasurementTarget: Entry] = [:]
  @ObservationIgnored private var activePartIDs: [UUID] = []
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var completions: [MeasurementTarget: Completion] = [:]
  private var sessionID = UUID()

  @Observable fileprivate final class Completion {
    var revision: UInt64 = 0
  }

  convenience init() {
    self.init(measureRemaining: { PostLength.remaining($0) })
  }

  init(
    measureRemaining: @escaping (String) -> Int,
    measureRemainingOffMain: (@Sendable (String) async -> Int)? = nil
  ) {
    self.measureRemaining = measureRemaining
    self.measureRemainingOffMain =
      measureRemainingOffMain ?? Self.defaultMeasureRemainingOffMain
  }

  nonisolated static func requiresAsynchronousMeasurement(_ text: String) -> Bool {
    ComposerTextCounting.requiresAsynchronousMeasurement(text)
  }

  nonisolated static func defaultMeasureRemainingOffMain(_ text: String) async -> Int {
    PostLength.remaining(text)
  }

  var cachedThreadPartCount: Int { entries.count - (hasCachedRoot ? 1 : 0) }
  var hasCachedRoot: Bool { entries[.root] != nil }

  func reset() {
    cancelPendingMeasurements()
    sessionID = UUID()
    entries.removeAll()
    activePartIDs.removeAll()
    completions.removeAll()
  }

  func cancelPendingMeasurements() { generation &+= 1 }

  func syncThreadPartIDs(_ partIDs: [UUID]) {
    let bounded = partIDs.prefix(Self.maximumThreadPartCount)
    guard !activePartIDs.elementsEqual(bounded) else { return }
    activePartIDs = Array(bounded)
    entries = entries.filter { isActive($0.key) }
    completions = completions.filter { isActive($0.key) }
  }

  private func isActive(_ target: MeasurementTarget) -> Bool {
    switch target {
    case .root: true
    case .threadPart(let id): activePartIDs.contains(id)
    }
  }

  private func target(at index: Int?) -> MeasurementTarget? {
    guard let index else { return .root }
    guard activePartIDs.indices.contains(index) else { return nil }
    return .threadPart(activePartIDs[index])
  }

  private func completion(for target: MeasurementTarget) -> Completion {
    if let existing = completions[target] { return existing }
    let value = Completion()
    completions[target] = value
    return value
  }

  private func count(_ text: String, for target: MeasurementTarget?) -> Int {
    guard let target else { return measureRemaining(text) }
    if let cached = entries[target], cached.text == text { return cached.remaining }
    let value = measureRemaining(text)
    entries[target] = Entry(text: text, remaining: value)
    return value
  }

  private func displayCount(_ text: String, for target: MeasurementTarget?) -> Int? {
    guard Self.requiresAsynchronousMeasurement(text) else { return count(text, for: target) }
    guard let target else { return nil }
    _ = sessionID
    _ = completion(for: target).revision
    guard let result = entries[target], result.text == text else { return nil }
    return result.remaining
  }

  func rootRemaining(for text: String) -> Int {
    count(text, for: .root)
  }

  func threadPartRemaining(id: UUID, text: String, partIDs: [UUID]) -> Int {
    syncThreadPartIDs(partIDs)
    return count(text, for: activePartIDs.contains(id) ? .threadPart(id) : nil)
  }

  func eligibility(
    for content: UnsentContent, scheduled: Bool, partIDs: [UUID]
  ) -> UnsentEligibility {
    syncThreadPartIDs(partIDs)
    return UnsentEligibility.content(content, scheduled: scheduled) { index, text in
      count(text, for: target(at: index))
    }
  }

  func isSaveDisabled(
    editable: Bool,
    hasRemoteChanges: @autoclosure () -> Bool,
    content: UnsentContent,
    scheduled: Bool,
    date: Date,
    now: Date = .now,
    partIDs: [UUID]
  ) -> Bool {
    !editable || !hasRemoteChanges()
      || eligibility(for: content, scheduled: scheduled, partIDs: partIDs) != .supported
      || (scheduled && (try? ScheduleTime.seconds(date, now: now)) == nil)
  }

  func displayRootRemaining(for text: String) -> Int? {
    displayCount(text, for: .root)
  }

  func displayThreadPartRemaining(id: UUID, text: String, partIDs: [UUID]) -> Int? {
    syncThreadPartIDs(partIDs)
    return displayCount(text, for: activePartIDs.contains(id) ? .threadPart(id) : nil)
  }

  func displayEligibility(
    for content: UnsentContent, scheduled: Bool, partIDs: [UUID]
  ) -> UnsentEligibility? {
    syncThreadPartIDs(partIDs)
    var pending = false
    let result = UnsentEligibility.content(content, scheduled: scheduled) { index, text in
      guard let value = displayCount(text, for: target(at: index)) else {
        pending = true
        return -1
      }
      return value
    }
    return pending ? nil : result
  }

  func isDisplaySaveDisabled(
    editable: Bool,
    hasRemoteChanges: @autoclosure () -> Bool,
    content: UnsentContent,
    scheduled: Bool,
    date: Date,
    now: Date = .now,
    partIDs: [UUID]
  ) -> Bool {
    !editable || !hasRemoteChanges()
      || displayEligibility(for: content, scheduled: scheduled, partIDs: partIDs) != .supported
      || (scheduled && (try? ScheduleTime.seconds(date, now: now)) == nil)
  }

  func isDisplayPublishDisabled(
    canPublish: Bool,
    content: UnsentContent,
    partIDs: [UUID]
  ) -> Bool {
    !canPublish
      || displayEligibility(for: content, scheduled: false, partIDs: partIDs) != .supported
  }

  // Changes to short parts and measurement completions must not restart long counts.
  func asynchronousMeasurementTaskID(
    for content: UnsentContent, partIDs: [UUID]
  ) -> AsynchronousMeasurementTaskID? {
    var segments: [MeasurementSegment] = []
    if let text = content.text, Self.requiresAsynchronousMeasurement(text) {
      segments.append(MeasurementSegment(target: .root, text: text))
    }
    if let parts = content.thread {
      let trackedCount = min(parts.count, min(partIDs.count, Self.maximumThreadPartCount))
      for index in 0..<trackedCount {
        if let text = parts[index]["status"]?.stringValue,
          Self.requiresAsynchronousMeasurement(text)
        {
          segments.append(MeasurementSegment(target: .threadPart(partIDs[index]), text: text))
        }
      }
    }
    guard !segments.isEmpty else { return nil }
    return AsynchronousMeasurementTaskID(sessionID: sessionID, segments: segments)
  }

  func measure(_ taskID: AsynchronousMeasurementTaskID, partIDs: [UUID]) async {
    guard !Task.isCancelled, sessionID == taskID.sessionID else { return }
    syncThreadPartIDs(partIDs)
    generation &+= 1
    let ticket = generation
    var batch: [String: Int] = [:]
    for segment in taskID.segments {
      guard !Task.isCancelled, generation == ticket else { return }
      let target = segment.target
      guard isActive(target) else { continue }
      let previous = entries[target]?.text
      if previous == segment.text {
        batch[segment.text] = entries[target]?.remaining
        continue
      }
      let remaining: Int
      if let value = batch[segment.text] {
        remaining = value
      } else {
        remaining = await ComposerTextCounting.measure(segment.text, using: measureRemainingOffMain)
        guard !Task.isCancelled, generation == ticket else { return }
        batch[segment.text] = remaining
      }
      // A short edit can finish synchronously while the long count is suspended.
      guard isActive(target), entries[target]?.text == previous else { continue }
      entries[target] = Entry(text: segment.text, remaining: remaining)
      completion(for: target).revision &+= 1
    }
  }
}

#if canImport(UIKit)
  import SwiftUI

  struct UnsentEditorMetricsObserver: View {
    private nonisolated struct TaskID: Equatable, Sendable {
      let owner: AccountRef
      let measurement: UnsentEditorMetrics.AsynchronousMeasurementTaskID?
    }

    let metrics: UnsentEditorMetrics
    let owner: AccountRef
    let content: UnsentContent
    let partIDs: [UUID]

    var body: some View {
      let measurement = metrics.asynchronousMeasurementTaskID(for: content, partIDs: partIDs)
      Color.clear
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: TaskID(owner: owner, measurement: measurement)) {
          guard let measurement else {
            metrics.cancelPendingMeasurements()
            return
          }
          await metrics.measure(measurement, partIDs: partIDs)
        }
    }
  }

  struct UnsentEditorRootRemainingCount: View {
    let metrics: UnsentEditorMetrics
    let text: String
    let identifier: String
    let owner: AccountRef

    var body: some View {
      ComposerRemainingCount(
        remaining: metrics.displayRootRemaining(for: text),
        identifier: identifier, owner: owner
      ).inEditorTools()
    }
  }

  struct UnsentThreadPartRemainingCount: View {
    let metrics: UnsentEditorMetrics
    let partID: UUID
    let text: String
    let partIDs: [UUID]
    let identifier: String
    let owner: AccountRef

    var body: some View {
      ComposerRemainingCount(
        remaining: metrics.displayThreadPartRemaining(id: partID, text: text, partIDs: partIDs),
        identifier: identifier, owner: owner
      ).inEditorTools()
    }
  }

  /// Toolbar primary action isolated from `UnsentEditorView` so async eligibility completion
  /// redraws only this button. Stays disabled while any required long segment is pending.
  struct UnsentEditorPrimaryAction: View {
    let metrics: UnsentEditorMetrics
    let showsPublishAction: Bool
    let canPublishSavedDraft: Bool
    let editable: Bool
    let hasRemoteChanges: Bool
    let content: UnsentContent
    let scheduled: Bool
    let date: Date
    let partIDs: [UUID]
    let saveTitle: LocalizedStringKey
    let publishSavedDraft: () -> Void
    let saveToX: () -> Void

    var body: some View {
      if showsPublishAction {
        Button(role: .confirm, action: publishSavedDraft) {
          ComposerPrimaryActionLabel(title: "Publish")
        }
        .disabled(
          metrics.isDisplayPublishDisabled(
            canPublish: canPublishSavedDraft,
            content: content,
            partIDs: partIDs)
        )
        .accessibilityIdentifier("unsent-publish")
      } else {
        // Only a scheduled post's time goes stale, so only then does the button tick.
        TimelineView(ScheduleCheckTimeline(active: scheduled)) { context in
          Button(role: .confirm, action: saveToX) {
            ComposerPrimaryActionLabel(title: saveTitle)
          }
          .disabled(
            metrics.isDisplaySaveDisabled(
              editable: editable,
              hasRemoteChanges: hasRemoteChanges,
              content: content,
              scheduled: scheduled,
              date: date,
              now: context.date,
              partIDs: partIDs)
          )
          .accessibilityIdentifier("unsent-save")
        }
      }
    }
  }
#endif
