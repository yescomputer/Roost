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
    perform: @escaping @MainActor () -> Void
  ) {
    guard active, self.owner == owner, pending == nil else { return }
    if required {
      pending = Request(
        owner: owner, title: title, heading: heading ?? title, cancelTitle: cancelTitle,
        message: message, perform: perform)
    } else {
      perform()
    }
  }
  func confirm(_ id: UUID) {
    guard let request = pending, request.id == id else { return }
    pending = nil
    guard active, owner == request.owner else { return }
    request.perform()
  }
  func cancel() { pending = nil }
}

struct ActionConfirmationPresenter: ViewModifier {
  let confirmation: ActionConfirmation
  let owner: AccountRef
  var accountLabel: String? = nil
  @Environment(\.scenePhase) private var scenePhase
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
        Button(request.title) { confirmation.confirm(request.id) }
        Button(request.cancelTitle, role: .cancel) { confirmation.cancel() }
      } message: { request in
        Text(
          verbatim: [
            accountLabel.map { String(localized: "Using account: \($0)") }, request.message,
          ].compactMap { $0 }.joined(separator: "\n"))
      }
  }
}
