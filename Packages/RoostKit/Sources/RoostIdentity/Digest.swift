import CryptoKit
public import Foundation

private let lowercaseHexDigits = Array("0123456789abcdef".utf8)

extension Sequence<UInt8> {
  /// Two lowercase hexadecimal digits per byte, the same text as `String(format: "%02x", byte)`
  /// joined, without a C variadic call.
  public var lowercaseHex: String {
    var digits: [UInt8] = []
    digits.reserveCapacity(underestimatedCount * 2)
    for byte in self {
      digits.append(lowercaseHexDigits[Int(byte >> 4)])
      digits.append(lowercaseHexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: digits, as: UTF8.self)
  }
}

extension Int {
  /// Decimal digits left-padded with zeros to at least `width` characters, a leading `-` counting
  /// toward the width: the same text as `String(format: "%0<width>d", self)` without a C variadic
  /// call or locale-sensitive formatting.
  public func zeroPadded(toWidth width: Int) -> String {
    let sign = self < 0 ? "-" : ""
    let digits = String(magnitude)
    let padding = Swift.max(0, width - sign.count - digits.count)
    return sign + String(repeating: "0", count: padding) + digits
  }
}

extension Data {
  /// Lowercase hexadecimal SHA-256 of these bytes.
  public var sha256Hex: String {
    SHA256.hash(data: self).lowercaseHex
  }

  /// A value's JSON with sorted keys: stable bytes for digests and file names.
  public static func sortedJSON(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }
}
