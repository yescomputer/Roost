import Foundation
import RoostDomain
import RoostLinks
import SwiftUI

nonisolated enum ReadingCountFormat {
  static func string(_ value: Int, style: CountDisplay, locale: Locale) -> String {
    switch style {
    case .compact: value.formatted(.number.notation(.compactName).locale(locale))
    case .full: value.formatted(.number.locale(locale))
    }
  }
  /// A compact count in whole units ("12K" for 12.3K), for a row the usual form does not fit.
  /// The full style is never shortened.
  static func short(_ value: Int, style: CountDisplay, locale: Locale) -> String {
    switch style {
    case .compact:
      value.formatted(
        .number.notation(.compactName).precision(.fractionLength(0)).locale(locale))
    case .full: string(value, style: style, locale: locale)
    }
  }
}

struct ReadingCount: View {
  let value: Int
  var noun: ReadingCountNoun? = nil
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.locale) private var locale
  var body: some View {
    HStack(spacing: 4) {
      Text(
        verbatim: ReadingCountFormat.string(
          value, style: preferences?.countDisplay ?? .compact, locale: locale))
      if let noun { Text(verbatim: noun.title(for: value)) }
    }
  }
}

enum ReadingCountNoun {
  case members, followers
  func title(for count: Int) -> String {
    switch (self, count == 1) {
    case (.members, true): String(localized: "Member")
    case (.members, false): String(localized: "Members")
    case (.followers, true): String(localized: "Follower")
    case (.followers, false): String(localized: "Followers")
    }
  }
}

nonisolated struct ProfileCopyValue: Identifiable, Equatable {
  enum Field: String { case name, username, biography, website, link }
  let id: Field
  let value: String
  static func values(_ user: UserRowModel, stripTracking: Bool = true)
    -> [Self]
  {
    guard user.available, user.hasIdentityDetails else { return [] }
    var fields: [(Field, String?)] = [
      (.name, user.name), (.username, user.username), (.biography, user.bio),
      (
        .website,
        user.website.map {
          (stripTracking ? SafeTextURL.removingTracking(from: $0) : $0).absoluteString
        }
      ),
    ]
    fields.append((.link, user.username.flatMap(CanonicalLink.user)?.absoluteString))
    return fields.compactMap { field, value in
      guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return nil
      }
      return Self(id: field, value: value)
    }
  }
}

struct ProfileCopyActions: View {
  let user: UserRowModel
  @Environment(\.readingServices.preferences) private var preferences
  var body: some View {
    let fields = ProfileCopyValue.values(
      user, stripTracking: preferences?.stripLinkTracking ?? true)
    if fields.count == 1, let field = fields.first {
      copyButton(field)
    } else if !fields.isEmpty {
      ReadingMenu {
        ForEach(fields) { field in
          copyButton(field)
        }
      } label: {
        Label("Copy", systemImage: "doc.on.doc")
      }.accessibilityIdentifier("profile-copy-menu")
    }
    if let link = user.username.flatMap(CanonicalLink.user) {
      ShareLink(item: link) { Label("Share profile", systemImage: "square.and.arrow.up") }
    }
  }
  private func copyButton(_ field: ProfileCopyValue) -> some View {
    Button {
      ReadingClipboard.copy(field.value)
    } label: {
      Label(title(field.id), systemImage: symbol(field.id))
    }.accessibilityIdentifier("profile-copy-" + field.id.rawValue)
  }
  private func title(_ field: ProfileCopyValue.Field) -> String {
    switch field {
    case .name: String(localized: "Copy name")
    case .username: String(localized: "Copy username")
    case .biography: String(localized: "Copy biography")
    case .website: String(localized: "Copy website")
    case .link: String(localized: "Copy profile link")
    }
  }
  private func symbol(_ field: ProfileCopyValue.Field) -> String {
    switch field {
    case .name: "person"
    case .username: "at"
    case .biography: "text.alignleft"
    case .website: "globe"
    case .link: "link"
    }
  }
}
