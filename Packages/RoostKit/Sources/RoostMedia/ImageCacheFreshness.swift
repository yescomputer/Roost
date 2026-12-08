import Foundation
import RoostNetworking
import Synchronization

enum ImageCacheFreshness {
  /// Returns nil only when the server supplied no freshness lifetime; the cache applies its local policy.
  static func maxAge(_ response: NetworkResponse, now: Date = Date()) -> TimeInterval? {
    let directives = (response.headers["cache-control"] ?? "").lowercased().split(separator: ",")
      .map {
        $0.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      }
    if directives.contains(where: { $0.first == "no-cache" }) { return 0 }
    let ages = directives.filter { $0.first == "max-age" }
    let serverDate = response.headers["date"].flatMap(date)
    let received = response.responseReceivedAt ?? now
    let started = response.requestStartedAt ?? received
    let apparentAge = serverDate.map { max(0, received.timeIntervalSince($0)) } ?? 0
    let headerAge: Double
    if let raw = response.headers["age"] {
      guard let parsed = seconds(raw) else { return 0 }
      headerAge = parsed
    } else {
      headerAge = 0
    }
    let delay = max(0, received.timeIntervalSince(started))
    let residence = max(0, now.timeIntervalSince(received))
    let age = max(apparentAge, headerAge + delay) + residence
    if !ages.isEmpty {
      guard ages.count == 1, ages[0].count == 2, let maxAge = seconds(ages[0][1]) else { return 0 }
      return max(0, maxAge - age)
    }
    if let expires = response.headers["expires"] {
      guard let expiration = date(expires) else { return 0 }
      let origin = serverDate ?? received
      return max(0, expiration.timeIntervalSince(origin) - age)
    }
    return nil
  }
  private static func seconds(_ raw: String) -> Double? {
    var value = raw.trimmingCharacters(in: .whitespaces)
    if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
      value.removeFirst()
      value.removeLast()
    }
    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    // RFC 9111 delta-seconds overflow sentinel. Local cache policy still caps the lifetime.
    let maximum: UInt64 = 2_147_483_648
    return Double(min(UInt64(value) ?? maximum, maximum))
  }
  /// RFC 9110 HTTP-date. The preferred IMF-fixdate is parsed without allocating a formatter;
  /// the two obsolete forms recipients must still accept share one locked, reused formatter.
  static func date(_ raw: String) -> Date? {
    if let fixed = imfFixdate(raw) { return fixed }
    return obsoleteFormatter.withLock { formatter in
      for format in ["EEEE',' dd-MMM-yy HH':'mm':'ss z", "EEE MMM d HH':'mm':'ss yyyy"] {
        formatter.dateFormat = format
        if let value = formatter.date(from: raw) { return value }
      }
      return nil
    }
  }
  private static let obsoleteFormatter: Mutex<DateFormatter> = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return Mutex(formatter)
  }()
  private static let months = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
  ].map { Array($0.utf8) }
  private static let weekdays = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].map {
    Array($0.utf8)
  }
  /// `Sun, 06 Nov 1994 08:49:37 GMT`: fixed width, so each field is at a known offset.
  private static func imfFixdate(_ raw: String) -> Date? {
    var utf8 = raw.utf8[...]
    while utf8.first == 32 { utf8 = utf8.dropFirst() }
    while utf8.last == 32 { utf8 = utf8.dropLast() }
    let bytes = Array(utf8)
    guard bytes.count == 29, bytes[3] == 44, bytes[4] == 32, bytes[7] == 32, bytes[11] == 32,
      bytes[16] == 32, bytes[19] == 58, bytes[22] == 58, bytes[25] == 32,
      bytes[26...28].elementsEqual("GMT".utf8),
      weekdays.contains(where: { $0.elementsEqual(bytes[0..<3]) }),
      let monthIndex = months.firstIndex(where: { $0.elementsEqual(bytes[8..<11]) }),
      let day = digits(bytes[5..<7]), let year = digits(bytes[12..<16]),
      let hour = digits(bytes[17..<19]), let minute = digits(bytes[20..<22]),
      let second = digits(bytes[23..<25]),
      (1...31).contains(day), hour < 24, minute < 60, second < 61
    else { return nil }
    let month = monthIndex + 1
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard day <= lengths[monthIndex] else { return nil }
    // Days from 1970-01-01 in the proleptic Gregorian calendar (civil-from-days inverse).
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let days = era * 146_097 + doe - 719_468
    let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second
    return Date(timeIntervalSince1970: TimeInterval(seconds))
  }
  private static func digits(_ bytes: ArraySlice<UInt8>) -> Int? {
    var value = 0
    for byte in bytes {
      guard (48...57).contains(byte) else { return nil }
      value = value * 10 + Int(byte - 48)
    }
    return value
  }
}
