import Foundation
import Observation
import RoostIdentity
import SwiftUI

/// Holds one user intent in memory. Cancellation never reaches a remote coordinator.
@MainActor @Observable final class ActionConfirmation {
  struct Request: Identifiable {
    let id = UUID()
    let owner: AccountRef
    let title: String
    let heading: String
    let cancelTitle: String
    let message: String
    /// What the answer taps, such as a like's light press (`ReadingHaptic`); the question does not.
    let haptic: ReadingHaptic?
    let perform: @MainActor () -> Void
  }
  private(set) var pending: Request?
  let owner: AccountRef
  private var active = false
  init(owner: AccountRef) { self.owner = owner }
  func setActive(_ active: Bool) {
    if !active { cancel() }
    self.active = active
  }
  func request(
    owner: AccountRef, title: String, message: String, required: Bool,
    heading: String? = nil, cancelTitle: String = String(localized: "Cancel"),
    haptic: ReadingHaptic? = nil, perform: @escaping @MainActor () -> Void
  ) {
    guard active, self.owner == owner, pending == nil else { return }
    if required {
      pending = Request(
        owner: owner, title: title, heading: heading ?? title, cancelTitle: cancelTitle,
        message: message, haptic: haptic, perform: perform)
    } else {
      perform()
    }
  }
  /// Carries out the request the reader answered yes to; returns what the answer taps.
  @discardableResult func confirm(_ id: UUID) -> ReadingHaptic? {
    guard let request = pending, request.id == id else { return nil }
    pending = nil
    guard active, owner == request.owner else { return nil }
    request.perform()
    return request.haptic
  }
  func cancel() { pending = nil }
}

struct ActionConfirmationPresenter: ViewModifier {
  let confirmation: ActionConfirmation
  let owner: AccountRef
  var accountLabel: String? = nil
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.readingServices.preferences) private var preferences
  func body(content: Content) -> some View {
    content
      .onAppear { confirmation.setActive(confirmation.owner == owner && scenePhase == .active) }
      .onChange(of: owner) {
        confirmation.setActive(confirmation.owner == owner && scenePhase == .active)
      }
      .onChange(of: scenePhase) {
        confirmation.setActive(confirmation.owner == owner && scenePhase == .active)
      }
      .onDisappear { confirmation.setActive(false) }
      .alert(
        confirmation.pending?.heading ?? String(localized: "Confirm action"),
        isPresented: Binding(
          get: { confirmation.pending != nil }, set: { if !$0 { confirmation.cancel() } }),
        presenting: confirmation.pending
      ) { request in
        Button(request.title) { confirmation.confirm(request.id)?.play(preferences) }
        Button(request.cancelTitle, role: .cancel) { confirmation.cancel() }
      } message: { request in
        Text(
          verbatim: [
            accountLabel.map { String(localized: "Using account: \($0)") }, request.message,
          ].compactMap { $0 }.joined(separator: "\n"))
      }
  }
}
