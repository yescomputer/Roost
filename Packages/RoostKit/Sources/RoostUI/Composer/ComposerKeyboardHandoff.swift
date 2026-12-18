#if canImport(UIKit)
  import UIKit

  /// The keyboard leaves before a page that shrinks toward the top of the screen starts to,
  /// so it never falls over the shrinking page.
  @MainActor enum ComposerKeyboardHandoff {
    /// Runs `resign`, then returns once the keyboard it lowered has gone. Without a keyboard on
    /// screen (none was up, or a hardware keyboard) no hide is announced and it returns after
    /// `announcement`; it never waits past `limit`.
    static func resign(
      _ resign: () -> Void,
      announcement: Duration = .milliseconds(80),
      limit: Duration = .milliseconds(600)
    ) async {
      let wait = Wait()
      let center = NotificationCenter.default
      let willHide = center.addObserver(
        forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main
      ) { _ in MainActor.assumeIsolated { wait.hiding = true } }
      let didHide = center.addObserver(
        forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main
      ) { _ in MainActor.assumeIsolated { wait.hidden = true } }
      defer {
        center.removeObserver(willHide)
        center.removeObserver(didHide)
      }
      resign()
      let clock = ContinuousClock()
      let start = clock.now
      while !wait.hidden, clock.now - start < limit {
        if !wait.hiding, clock.now - start >= announcement { return }
        try? await Task.sleep(for: .milliseconds(16))
      }
    }

    @MainActor private final class Wait {
      var hiding = false
      var hidden = false
    }
  }
#endif
