import Foundation
import RoostDomain

/// The appearance and accent the app last showed, kept in the standard defaults so a launch
/// draws its first frame (the loading page, then the empty shell) in them, instead of switching
/// from the system's light to the chosen dark, Dim or Paper once the preferences have been read.
/// It only mirrors `PreferencesModel`, which stays the one place a choice is made and saved.
nonisolated struct LaunchAppearance: Equatable, Sendable {
  static let key = "roost.launch-appearance"
  var appearance: AppAppearance = .system
  var accent: AccentChoice = .system

  init(appearance: AppAppearance = .system, accent: AccentChoice = .system) {
    self.appearance = appearance
    self.accent = accent
  }

  /// Reads `stored`; anything it does not recognise falls back to the system's.
  init(stored: String?) {
    let parts = (stored ?? "").split(separator: " ").map(String.init)
    appearance = parts.first.flatMap(AppAppearance.init(rawValue:)) ?? .system
    accent = parts.dropFirst().first.flatMap(AccentChoice.init(rawValue:)) ?? .system
  }

  var stored: String { "\(appearance.rawValue) \(accent.rawValue)" }

  static func read() -> LaunchAppearance {
    LaunchAppearance(stored: UserDefaults.standard.string(forKey: key))
  }

  func write() {
    UserDefaults.standard.set(stored, forKey: Self.key)
  }
}
