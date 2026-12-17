import Foundation
import Observation
import RoostApplication
import RoostPlatform
import SwiftUI

/// A local scheduler rejection pauses controls, never schedules a network retry.
@MainActor @Observable final class LocalRequestCooldown {
  private(set) var until: Date?
  var waiting: Bool { until != nil }
  @ObservationIgnored private var timer: Task<Void, Never>?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private let wait: @Sendable (Duration) async throws -> Void

  init(
    wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.wait = wait
  }
  @discardableResult func record(_ error: any Error) -> Bool {
    guard let duration = ApplicationErrors.localRetryAfter(for: error) else { return false }
    record(after: duration)
    return true
  }
  func record(after duration: Duration) {
    let components = duration.components
    let seconds = max(0, Double(components.seconds) + Double(components.attoseconds) / 1e18)
    begin(until: Date().addingTimeInterval(seconds), duration: duration)
  }
  func adopt(_ other: LocalRequestCooldown) {
    if let until = other.until {
      begin(until: until, duration: .seconds(max(0, until.timeIntervalSinceNow)))
    }
  }
  private func begin(until: Date, duration: Duration) {
    if let current = self.until, current >= until { return }
    reset()
    self.until = until
    let token = generation
    let wait = wait
    timer = Task { @MainActor [weak self] in
      do { try await wait(duration) } catch { return }
      guard let self, self.generation == token else { return }
      self.until = nil
      self.timer = nil
    }
  }
  func reset() {
    generation = UUID()
    timer?.cancel()
    timer = nil
    until = nil
  }
}

/// The wait before X can be asked again, as a status: an hourglass, then the reason and the
/// time left. Over a page's edge (`bar`) it takes a status bar's column and padding.
struct LocalRequestCooldownNotice: View {
  let cooldown: LocalRequestCooldown
  var bar = false
  var body: some View {
    if let until = cooldown.until {
      let notice = Label {
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          Text("Requests are too close together. Try again when the timer ends.")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("local-request-wait")
          Text(until, style: .timer).monospacedDigit()
            .accessibilityIdentifier("local-request-countdown")
        }
      } icon: {
        Image(systemName: "hourglass").accessibilityHidden(true)
      }
      .font(.footnote).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      if bar {
        notice.pageStatusBarLayout().transition(.opacity)
      } else {
        notice
      }
    }
  }
}
