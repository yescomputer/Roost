import RoostDomain
import Testing

struct PollDurationTests {
  @Test(arguments: [5, 6, 59, 60, 61, 1439, 1440, 1501, 10079, 10080])
  func supportedDurationsPreserveEveryMinute(total: Int) throws {
    let duration = try #require(PollDuration(totalMinutes: total))
    #expect(duration.totalMinutes == total)
    #expect(duration.days * 1440 + duration.hours * 60 + duration.minutes == total)
    for component in [PollDuration.Component.days, .hours, .minutes] {
      #expect(duration.values(for: component).contains(duration.value(for: component)))
      #expect(duration.replacing(component, with: duration.value(for: component)) == duration)
    }
  }

  @Test(arguments: [Int.min, -1, 0, 1, 4, 10081, Int.max])
  func unknownOrUnsupportedStoredDurationsAreNotSilentlyAdjusted(total: Int) {
    #expect(PollDuration(totalMinutes: total) == nil)
  }

  @Test func changingDaysAndHoursKeepsAValidDurationAtBothBoundaries() throws {
    let mixed = try #require(PollDuration(totalMinutes: 1501))
    let maximum = try #require(mixed.replacing(.days, with: 7))
    #expect(maximum.totalMinutes == 10080 && maximum.hours == 0 && maximum.minutes == 0)
    #expect(maximum.values(for: .hours) == 0...0 && maximum.values(for: .minutes) == 0...0)
    #expect(maximum.replacing(.hours, with: 1) == nil)
    #expect(maximum.replacing(.minutes, with: 1) == nil)
    let minimum = try #require(maximum.replacing(.days, with: 0))
    #expect(minimum.totalMinutes == 5 && minimum.values(for: .minutes) == 5...59)
    #expect(minimum.replacing(.minutes, with: 4) == nil)
    let hour = try #require(PollDuration(totalMinutes: 60))
    #expect(hour.replacing(.hours, with: 0)?.totalMinutes == 5)
    #expect(mixed.replacing(.days, with: 0)?.totalMinutes == 61)
    #expect(mixed.replacing(.hours, with: 0)?.totalMinutes == 1441)
  }

  @Test(arguments: [Int.min, -1, Int.max])
  func unitEditsRejectInvalidValuesWithoutOverflow(value: Int) throws {
    let day = try #require(PollDuration(totalMinutes: PollDuration.defaultMinutes))
    for component in [PollDuration.Component.days, .hours, .minutes] {
      #expect(day.replacing(component, with: value) == nil)
    }
    #expect(day.replacing(.days, with: 8) == nil)
    #expect(day.replacing(.hours, with: 24) == nil)
    #expect(day.replacing(.minutes, with: 60) == nil)
  }
}
