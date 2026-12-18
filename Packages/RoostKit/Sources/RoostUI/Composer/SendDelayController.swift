import Foundation
import Observation
import RoostDomain
import RoostIdentity
import SwiftUI

/// A foreground-only hold over an already durable draft, never a second publishing queue.
/// A new process restores the draft normally and has no timer to resume automatically.
@MainActor @Observable final class SendDelayController {
  enum Phase: Equatable {
    case idle, saving
    case waiting(Date)
    case paused, sending
  }
  private(set) var phase = Phase.idle
  private(set) var changed = false
  var locksEditing: Bool { phase != .idle }
  var isWaiting: Bool { if case .waiting = phase { true } else { false } }
  var showsFeedback: Bool { phase == .saving || isWaiting || phase == .paused || changed }
  @ObservationIgnored let owner: AccountRef
  @ObservationIgnored private var active = false
  @ObservationIgnored private var token = UUID()
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var valid: (@MainActor () -> Bool)?
  @ObservationIgnored private var send: (@MainActor () async -> Void)?
  @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

  init(
    owner: AccountRef,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.owner = owner
    self.sleep = sleep
  }
  deinit { work?.cancel() }
  func owns(_ owner: AccountRef) -> Bool { self.owner == owner && active }
  func setActive(_ active: Bool) {
    self.active = active
    if !active { pause() }
  }
  func start(
    owner: AccountRef, delay: PostSendDelay,
    prepare: @escaping @MainActor () async -> Bool,
    valid: @escaping @MainActor () -> Bool,
    send: @escaping @MainActor () async -> Void
  ) {
    guard phase == .idle, owns(owner) else { return }
    let ticket = UUID()
    token = ticket
    phase = .saving
    changed = false
    self.valid = valid
    self.send = send
    work = Task { [weak self, sleep] in
      guard await prepare(), let self, self.token == ticket, !Task.isCancelled else {
        if let self, self.token == ticket { self.cancel() }
        return
      }
      guard self.owns(owner), valid() else {
        self.cancel()
        self.changed = true
        return
      }
      self.phase = .waiting(Date().addingTimeInterval(Double(delay.seconds)))
      do { try await sleep(.seconds(delay.seconds)) } catch {
        if self.token == ticket { self.pause() }
        return
      }
      guard self.token == ticket, !Task.isCancelled else { return }
      self.sendNow()
    }
  }
  func pause() {
    guard phase == .saving || isWaiting else { return }
    let saved = isWaiting
    token = UUID()
    work?.cancel()
    work = nil
    if saved {
      phase = .paused
    } else {
      phase = .idle
      valid = nil
      send = nil
    }
  }
  func cancel() {
    guard phase != .sending else { return }
    token = UUID()
    work?.cancel()
    work = nil
    valid = nil
    send = nil
    phase = .idle
    changed = false
  }
  func sendNow() {
    guard active, isWaiting || phase == .paused else { return }
    guard valid?() == true, let operation = send else {
      cancel()
      changed = true
      return
    }
    let ticket = UUID()
    token = ticket
    work?.cancel()
    valid = nil
    send = nil
    phase = .sending
    work = Task { [weak self] in
      await operation()
      guard let self, self.token == ticket else { return }
      self.phase = .idle
      self.work = nil
    }
  }
}

struct SendDelayLifecycle: ViewModifier {
  let controller: SendDelayController
  let owner: AccountRef
  @Environment(\.scenePhase) private var scenePhase
  func body(content: Content) -> some View {
    content
      .onAppear { controller.setActive(controller.owner == owner && scenePhase == .active) }
      .onChange(of: scenePhase) {
        controller.setActive(controller.owner == owner && scenePhase == .active)
      }
      .onChange(of: owner) {
        if controller.owner != owner { controller.cancel() }
        controller.setActive(controller.owner == owner && scenePhase == .active)
      }
      .onDisappear {
        controller.setActive(false)
        controller.cancel()
      }
  }
}

/// The post was saved as a draft before the wait began, so closing during it only stops the
/// send. People are told so, and can still send at once.
struct SendDelayCloseConfirmation: ViewModifier {
  @Binding var isPresented: Bool
  let controller: SendDelayController
  let message: LocalizedStringKey
  let close: () -> Void
  func body(content: Content) -> some View {
    content.alert("Stop sending?", isPresented: $isPresented) {
      Button("Send now") { controller.sendNow() }
        .accessibilityIdentifier("send-delay-close-send")
      Button("Stop sending", role: .destructive) {
        guard controller.phase != .sending else { return }
        controller.cancel()
        close()
      }
      .accessibilityIdentifier("send-delay-close-stop")
      Button("Keep waiting", role: .cancel) {}
    } message: {
      Text(message)
    }
  }
}

struct SendDelayControls: View {
  let controller: SendDelayController
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    if controller.showsFeedback {
      VStack(alignment: .leading, spacing: 8) {
        switch controller.phase {
        case .saving: StatusRow(working: Text("Saving draft before sending…"))
        case .waiting(let deadline):
          HStack {
            Text("Sending in")
            Text(deadline, style: .timer).monospacedDigit()
          }
          actions
        case .paused:
          Text("Sending paused. Your saved draft is kept.")
          actions
        case .idle, .sending: EmptyView()
        }
        if controller.changed { Text("The draft changed. Review it before sending.") }
      }.accessibilityElement(children: .contain).accessibilityIdentifier("send-delay")
        // Saving, then the countdown, then paused: the card resizes with its glass.
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: controller.phase)
        // A light tap as the countdown starts, so the wait is felt as well as seen.
        .sensoryFeedback(trigger: controller.isWaiting) { _, waiting in
          waiting && preferences?.haptics != false ? .impact(weight: .light) : nil
        }
    }
  }
  /// Side by side while both fit the width, stacked otherwise. Only the width decides: the bar
  /// is short of height under the editor, and a label wraps between its words rather than being
  /// cut short when the height runs out.
  private var actions: some View {
    ViewThatFits(in: .horizontal) {
      HStack { buttons }
      VStack(alignment: .leading) { buttons }
    }
  }
  @ViewBuilder private var buttons: some View {
    Button {
      controller.cancel()
    } label: {
      Text("Return to editing").fixedSize(horizontal: false, vertical: true)
    }
    .buttonStyle(.glass).controlSize(.large)
    .accessibilityShowsLargeContentViewer()
    .accessibilityIdentifier("send-delay-cancel")
    Button {
      controller.sendNow()
    } label: {
      Text("Send now").fixedSize(horizontal: false, vertical: true)
    }
    .buttonStyle(.glassProminent).controlSize(.large)
    .accessibilityShowsLargeContentViewer()
    .accessibilityIdentifier("send-delay-now")
  }
}
