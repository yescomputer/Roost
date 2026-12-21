package import Foundation

package enum ServerBackoff {
  /// RFC 9110: delay-seconds or HTTP-date. Very large integer hints must not wrap or retry early.
  package static func delay(_ header: String?, receivedAt: Date) -> Duration? {
    guard let header else { return nil }
    let value = header.trimmingCharacters(in: .whitespaces)
    guard !value.isEmpty else { return nil }
    if value.utf8.allSatisfy({ (48...57).contains($0) }) {
      return .seconds(Int64(value) ?? Int64.max)
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.isLenient = false
    formatter.twoDigitStartDate = formatter.calendar.date(
      byAdding: .year, value: -50, to: receivedAt)
    for format in [
      "EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
      "EEE MMM d HH:mm:ss yyyy",
    ] {
      formatter.dateFormat = format
      if let date = formatter.date(from: value) {
        let seconds = date.timeIntervalSince(receivedAt)
        guard seconds.isFinite else { return nil }
        return .seconds(max(0, seconds))
      }
    }
    return nil
  }
}
