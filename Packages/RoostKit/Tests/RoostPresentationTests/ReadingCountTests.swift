import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

struct ReadingCountTests {
  @Test @MainActor func listCountNounsFollowTheExactCountBeforeCompactFormatting() {
    for count in [0, 2, 1_000] {
      #expect(ReadingCountNoun.members.title(for: count) == String(localized: "Members"))
      #expect(ReadingCountNoun.followers.title(for: count) == String(localized: "Followers"))
    }
    #expect(ReadingCountNoun.members.title(for: 1) == String(localized: "Member"))
    #expect(ReadingCountNoun.followers.title(for: 1) == String(localized: "Follower"))
  }
  @Test func datesUseTheSameYearBoundaryEvenWithinTheRelativeWindow() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    let now = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 8)))
    let previousYear = try #require(
      calendar.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 23)))
    let thisYear = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 7)))
    let ancient = try #require(calendar.date(from: DateComponents(year: 2001, month: 1, day: 1)))
    #expect(ReadingDateFormat.style(for: previousYear, now: now, calendar: calendar) == .fullDate)
    #expect(ReadingDateFormat.style(for: thisYear, now: now, calendar: calendar) == .relative)
    #expect(
      ReadingDateFormat.absolute(
        ancient, now: now, alwaysYear: false,
        locale: Locale(identifier: "zh_CN"), calendar: calendar) == "2001年1月1日")
    #expect(
      ReadingDateFormat.absolute(
        previousYear, now: now, alwaysYear: false,
        locale: Locale(identifier: "en_US"), calendar: calendar) == "Dec 31, 2025")
    #expect(
      ReadingDateFormat.absolute(
        thisYear, now: now, alwaysYear: false,
        locale: Locale(identifier: "en_US"), calendar: calendar) == "Jan 1")
    let exact = ReadingDateFormat.absolute(
      thisYear, now: now, includesTime: true,
      locale: Locale(identifier: "en_GB"), calendar: calendar)
    #expect(exact.contains("2026") && exact.contains("07:00"))
  }

  @Test func fullNumbersPreserveExactValuesAndUseTheSelectedLocale() {
    #expect(
      ReadingCountFormat.string(12_345, style: .full, locale: Locale(identifier: "en_US"))
        == "12,345")
    #expect(
      ReadingCountFormat.string(12_345, style: .full, locale: Locale(identifier: "de_DE"))
        == "12.345")
    #expect(ReadingCountFormat.string(0, style: .full, locale: Locale(identifier: "en_US")) == "0")
    #expect(
      ReadingCountFormat.string(12_345, style: .compact, locale: Locale(identifier: "en_US"))
        != "12,345")
    #expect(PreferenceKey.countDisplay.defaultValue == "compact")
  }
  @Test func profileCopyIncludesOnlyPresentFieldsAndCanonicalLinks() {
    let user = UserRowModel(
      id: UserIdentity(userID: "copy-user"), name: "A", username: "public_name",
      avatar: nil, bio: "First line\n第二行", followers: nil, following: nil,
      website: URL(string: "https://example.invalid/profile"), available: true)
    let fields = ProfileCopyValue.values(user)
    #expect(fields.map(\.id) == [.name, .username, .biography, .website, .link])
    #expect(fields.first(where: { $0.id == .biography })?.value == "First line\n第二行")
    #expect(fields.last?.value == "https://x.com/public_name")
    let missing = UserRowModel(
      id: user.id, name: "A", username: "settings", avatar: nil,
      bio: "  ", followers: nil, following: nil, available: true)
    #expect(ProfileCopyValue.values(missing).map(\.id) == [.name, .username])
    let unavailable = UserRowModel(
      id: user.id, name: "A", username: nil, avatar: nil,
      bio: nil, followers: nil, following: nil, available: false)
    #expect(ProfileCopyValue.values(unavailable).isEmpty)
  }
}
