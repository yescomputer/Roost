public import Foundation

extension JSONValue {
  /// Parses a wire tree without probing every node through several failing Codable decodes.
  /// Integer identity, explicit nulls, first duplicate keys and numeric Codable semantics are
  /// preserved. Codable remains available for JSONValue fields in structured archives.
  public static func parse(_ data: Data) throws -> JSONValue {
    let bytes = Array(data)
    // JSONDecoder supports UTF-16/32 as well. Keep that compatibility outside the UTF-8 wire
    // path; a zero among the initial code units or a UTF-16 BOM identifies those encodings.
    if bytes.prefix(4).contains(0) || bytes.starts(with: [0xff, 0xfe])
      || bytes.starts(with: [0xfe, 0xff])
    {
      return try JSONDecoder().decode(JSONValue.self, from: data)
    }
    var reader = JSONTreeReader(bytes: bytes)
    return try reader.read()
  }
}

/// The UTF-8 grammar selects a node's type once. Foundation decodes only fractional/exponent
/// numbers, where Int64's exact decimal conversion differs from rounding a Double first.
private struct JSONTreeReader {
  let bytes: [UInt8]
  var index = 0

  private enum Frame {
    case array([JSONValue])
    case object([String: JSONValue], key: String)
  }

  mutating func read() throws -> JSONValue {
    if bytes.starts(with: [0xef, 0xbb, 0xbf]) { index = 3 }
    var frames: [Frame] = []
    var pending: JSONValue?
    while true {
      if let value = pending {
        guard let frame = frames.popLast() else {
          whitespace()
          guard index == bytes.count else { throw invalid() }
          return value
        }
        whitespace()
        switch consume frame {
        case .array(var values):
          values.append(value)
          if take(93) {
            pending = .array(values)
          } else {
            guard take(44) else { throw invalid() }
            whitespace()
            if take(93) {
              pending = .array(values)
            } else {
              frames.append(.array(values))
              pending = nil
            }
          }
        case .object(var values, let key):
          // JSONDecoder uses the first occurrence; JSONSerialization would use the last.
          if values[key] == nil { values[key] = value }
          if take(125) {
            pending = .object(values)
          } else {
            guard take(44) else { throw invalid() }
            whitespace()
            if take(125) {
              pending = .object(values)
            } else {
              frames.append(.object(values, key: try objectKey()))
              pending = nil
            }
          }
        }
        continue
      }
      whitespace()
      guard index < bytes.count else { throw invalid() }
      switch bytes[index] {
      case 110:
        try literal("null")
        pending = .null
      case 116:
        try literal("true")
        pending = .bool(true)
      case 102:
        try literal("false")
        pending = .bool(false)
      case 34: pending = .string(try string())
      case 91:
        guard frames.count < 512 else { throw invalid() }
        index += 1
        whitespace()
        if take(93) { pending = .array([]) } else { frames.append(.array([])) }
      case 123:
        guard frames.count < 512 else { throw invalid() }
        index += 1
        whitespace()
        if take(125) {
          pending = .object([:])
        } else {
          frames.append(.object([:], key: try objectKey()))
        }
      case 45, 48...57: pending = try number()
      default: throw invalid()
      }
    }
  }

  private mutating func objectKey() throws -> String {
    let key = try string()
    whitespace()
    guard take(58) else { throw invalid() }
    return key
  }

  private mutating func whitespace() {
    while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
  }

  private mutating func take(_ byte: UInt8) -> Bool {
    guard index < bytes.count, bytes[index] == byte else { return false }
    index += 1
    return true
  }

  private mutating func literal(_ text: StaticString) throws {
    let expected = Array(String(describing: text).utf8)
    guard bytes[index...].starts(with: expected) else { throw invalid() }
    index += expected.count
  }

  private mutating func string() throws -> String {
    guard take(34) else { throw invalid() }
    var start = index
    var escaped: [UInt8]?
    while index < bytes.count {
      let byte = bytes[index]
      if byte == 34 {
        let text: String?
        if var output = escaped {
          output.append(contentsOf: bytes[start..<index])
          text = String(bytes: output, encoding: .utf8)
        } else {
          text = String(bytes: bytes[start..<index], encoding: .utf8)
        }
        guard let text else { throw invalid() }
        index += 1
        return text
      }
      guard byte >= 32 else { throw invalid() }
      if byte != 92 {
        index += 1
        continue
      }
      if escaped == nil { escaped = [] }
      escaped?.append(contentsOf: bytes[start..<index])
      index += 1
      guard index < bytes.count else { throw invalid() }
      let escape = bytes[index]
      index += 1
      switch escape {
      case 34, 47, 92: escaped?.append(escape)
      case 98: escaped?.append(8)
      case 102: escaped?.append(12)
      case 110: escaped?.append(10)
      case 114: escaped?.append(13)
      case 116: escaped?.append(9)
      case 117:
        var scalar = try hexQuad()
        if (0xd800...0xdbff).contains(scalar) {
          guard take(92), take(117) else { throw invalid() }
          let low = try hexQuad()
          guard (0xdc00...0xdfff).contains(low) else { throw invalid() }
          scalar = 0x10000 + ((scalar - 0xd800) << 10) + low - 0xdc00
        }
        guard let decoded = Unicode.Scalar(scalar) else { throw invalid() }
        escaped?.append(contentsOf: String(decoded).utf8)
      default: throw invalid()
      }
      start = index
    }
    throw invalid()
  }

  private mutating func hexQuad() throws -> UInt32 {
    var result: UInt32 = 0
    for _ in 0..<4 {
      guard index < bytes.count else { throw invalid() }
      let byte = bytes[index]
      let digit: UInt32
      switch byte {
      case 48...57: digit = UInt32(byte - 48)
      case 65...70: digit = UInt32(byte - 65 + 10)
      case 97...102: digit = UInt32(byte - 97 + 10)
      default: throw invalid()
      }
      result = (result << 4) | digit
      index += 1
    }
    return result
  }

  private mutating func digits() {
    while index < bytes.count, (48...57).contains(bytes[index]) { index += 1 }
  }

  private mutating func number() throws -> JSONValue {
    let start = index
    _ = take(45)
    if !take(48) {
      guard index < bytes.count, (49...57).contains(bytes[index]) else { throw invalid() }
      digits()
    }
    if take(46) {
      let fraction = index
      digits()
      guard index > fraction else { throw invalid() }
    }
    if take(101) || take(69) {
      if !take(43) { _ = take(45) }
      let exponent = index
      digits()
      guard index > exponent else { throw invalid() }
    }
    let token = bytes[start..<index]
    if let integer = Int64(String(decoding: token, as: UTF8.self)) { return .integer(integer) }
    return try JSONDecoder().decode(DecimalToken.self, from: Data(token)).value
  }

  private struct DecimalToken: Decodable {
    let value: JSONValue
    init(from decoder: any Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let integer = try? container.decode(Int64.self) {
        value = .integer(integer)
      } else {
        value = .number(try container.decode(Double.self))
      }
    }
  }

  private func invalid() -> DecodingError {
    .dataCorrupted(.init(codingPath: [], debugDescription: "Invalid JSON payload"))
  }
}
