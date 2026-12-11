import Foundation

#if canImport(UIKit)
  import UIKit
#endif

/// Observes system memory warnings for the lifetime of an environment and serializes async cache
/// trimming on the main actor. Accepts a custom notification center and name so host tests can
/// drive the exact observer path without UIKit.
@MainActor final class MemoryWarningObserver {
  private let center: NotificationCenter
  private let handler: @MainActor () async -> Void
  private var token: (any NSObjectProtocol)?
  private var activeTask: Task<Void, Never>?

  #if canImport(UIKit)
    static let systemNotificationName = UIApplication.didReceiveMemoryWarningNotification
  #else
    static let systemNotificationName = Notification.Name("RoostMemoryWarningNotification")
  #endif

  init(
    center: NotificationCenter = .default,
    notificationName: Notification.Name = MemoryWarningObserver.systemNotificationName,
    handler: @escaping @MainActor () async -> Void
  ) {
    self.center = center
    self.handler = handler
    token = center.addObserver(forName: notificationName, object: nil, queue: .main) {
      [weak self] _ in
      Task { @MainActor [weak self] in
        self?.handleMemoryWarning()
      }
    }
  }

  isolated deinit {
    if let token { center.removeObserver(token) }
    activeTask?.cancel()
  }

  @discardableResult
  func handleMemoryWarning() -> Task<Void, Never> {
    let previous = activeTask
    let task = Task { @MainActor [handler] in
      await previous?.value
      await handler()
    }
    activeTask = task
    return task
  }
}
