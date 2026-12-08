public import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

public enum AppOpeningAction: Sendable, Equatable {
  case compose(String)
  case tab(AppTab)
}
/// Siri and Shortcuts show an intent's error only from `localizedStringResource`; any other
/// error reaches the person as a generic failure.
public nonisolated enum AppOpeningError: Error, LocalizedError,
  CustomLocalizedStringResourceConvertible,
  Sendable
{
  case busy, tooLarge
  public var localizedStringResource: LocalizedStringResource {
    switch self {
    case .busy: "Another opening request is waiting. Open Roost to finish it."
    case .tooLarge: "This text is too long to open in the editor."
    }
  }
  public var errorDescription: String? { String(localized: localizedStringResource) }
}
/// An injected foreground handoff. Nothing is published or written here. The main window that
/// became active last takes a request once its account, lock and existing presentations permit
/// it. When a post window is in front instead, it brings that main window forward, or opens one
/// when none is open.
@MainActor @Observable
public final class AppOpeningRequests {
  public struct Request: Sendable, Equatable {
    public let id: UUID
    public let action: AppOpeningAction
    public let owner: AccountRef?
  }
  /// The main window group's identifier, so a post window can open one.
  public static let mainWindowID = "main"
  public private(set) var pending: Request?
  public private(set) var owner: AccountRef?
  /// Open main windows, the one that became active most recently last.
  public private(set) var mainWindows: [UUID] = []
  @ObservationIgnored private var mainWindowRequested = false
  /// How each open main window is brought to the front.
  @ObservationIgnored private var showMainWindow: [UUID: @MainActor () -> Void] = [:]
  /// What a post window in front does with a request no main window has taken.
  public enum MainWindowClaim {
    case open
    case show(@MainActor () -> Void)
  }
  public init() {}
  public func submit(_ action: AppOpeningAction) throws {
    guard pending == nil else { throw AppOpeningError.busy }
    if case .compose(let text) = action, text.utf8.count > 65_536 { throw AppOpeningError.tooLarge }
    pending = Request(id: UUID(), action: action, owner: owner)
  }
  /// A main window came to the front; it takes the next request.
  public func bringForward(mainWindow id: UUID) {
    mainWindowRequested = false
    guard mainWindows.last != id else { return }
    mainWindows.removeAll { $0 == id }
    mainWindows.append(id)
  }
  /// How to bring this main window to the front while another window is in front.
  public func register(mainWindow id: UUID, show: @escaping @MainActor () -> Void) {
    showMainWindow[id] = show
  }
  /// A main window closed; the one active before it takes requests again.
  public func remove(mainWindow id: UUID) {
    mainWindows.removeAll { $0 == id }
    showMainWindow[id] = nil
  }
  /// Whether this main window is the one requests go to.
  public func takesRequests(in id: UUID) -> Bool { mainWindows.last == id }
  /// Once per waiting request: bring the last active main window forward, or open one when
  /// none is open. Nil when nothing waits, the window was already asked for, or the main window
  /// cannot be shown from here.
  public func claimMainWindow() -> MainWindowClaim? {
    guard pending != nil, !mainWindowRequested else { return nil }
    guard let front = mainWindows.last else {
      mainWindowRequested = true
      return .open
    }
    guard let show = showMainWindow[front] else { return nil }
    mainWindowRequested = true
    return .show(show)
  }
  public func bind(_ owner: AccountRef?) {
    guard self.owner != owner else { return }
    self.owner = owner
    if let expected = pending?.owner, expected != owner { pending = nil }
  }
  public func take(for owner: AccountRef) -> AppOpeningAction? {
    guard self.owner == owner, let request = pending,
      request.owner == nil || request.owner == owner
    else { return nil }
    pending = nil
    return request.action
  }
}
