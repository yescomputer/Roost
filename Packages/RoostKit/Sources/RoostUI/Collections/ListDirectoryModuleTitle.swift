import Foundation
import RoostDomain
import RoostIdentity

/// The account's Lists page names its two sections in the segments over them, so a module
/// header X sends with the same name ("Your Lists" under "Your lists") is not repeated in the
/// list. Other module headers (X's suggestions) keep theirs.
nonisolated enum ListDirectoryModuleTitle {
  static func shown(_ title: String?, query: QueryIdentity) -> String? {
    guard let title, let section = sectionNames(for: query) else { return title }
    let shown = normalized(title)
    return section.contains { normalized($0) == shown } ? nil : title
  }

  /// The section's name as the segment shows it and in English, which X may send instead.
  private static func sectionNames(for query: QueryIdentity) -> [String]? {
    switch query.timeline {
    case .lists:
      return [String(localized: "Your lists"), "Your lists"]
    case .userLists
    where query.child == UserListDirectory.memberships.rawValue
      && query.owner == query.account.userID:
      return [String(localized: "Lists you’re on"), "Lists you’re on"]
    default:
      return nil
    }
  }

  private static func normalized(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "’", with: "'")
      .lowercased()
  }
}
