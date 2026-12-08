import RoostMedia
import Testing

struct MediaDurationTests {
  @Test func remainingTimeUsesPositionAndClampsInvalidOrFinishedPlayback() {
    #expect(MediaDuration.remainingLabel(milliseconds: 65_000, elapsedSeconds: 5.2) == "1:00")
    #expect(MediaDuration.remainingLabel(milliseconds: 65_000, elapsedSeconds: 65) == "0:00")
    #expect(MediaDuration.remainingLabel(milliseconds: 65_000, elapsedSeconds: 999) == "0:00")
    #expect(MediaDuration.remainingLabel(milliseconds: 65_000, elapsedSeconds: .nan) == "1:05")
    #expect(MediaDuration.remainingLabel(milliseconds: 65_000, elapsedSeconds: -1) == "1:05")
    #expect(MediaDuration.remainingLabel(milliseconds: nil, elapsedSeconds: 1) == nil)
    #expect(MediaDuration.remainingLabel(milliseconds: Int.max, elapsedSeconds: 0) != nil)
    #expect(
      MediaDuration.remainingLabel(milliseconds: Int.max, elapsedSeconds: .greatestFiniteMagnitude)
        == "0:00")
  }
  @Test func missingAndInvalidDurationsStayAbsent() {
    #expect(MediaDuration.label(milliseconds: nil) == nil)
    #expect(MediaDuration.label(milliseconds: 0) == nil)
    #expect(MediaDuration.label(milliseconds: -1) == nil)
  }
  @Test func fractionsMinutesAndHoursHaveConsistentLabelsWithoutOverflow() {
    #expect(MediaDuration.label(milliseconds: 1) == "0:01")
    #expect(MediaDuration.label(milliseconds: 59_000) == "0:59")
    #expect(MediaDuration.label(milliseconds: 59_001) == "1:00")
    #expect(MediaDuration.label(milliseconds: 60_000) == "1:00")
    #expect(MediaDuration.label(milliseconds: 3_661_000) == "1:01:01")
    #expect(MediaDuration.label(milliseconds: Int.max) != nil)
  }
}
