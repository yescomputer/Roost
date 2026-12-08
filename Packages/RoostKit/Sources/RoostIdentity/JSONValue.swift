/// Null is explicit. Absence belongs to the enclosing object's key set.
public enum JSONValue: Sendable, Equatable, Codable {
  case null
  case bool(Bool)
  case integer(Int64)
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      self = .integer(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: JSONValue].self))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .integer(let value): try container.encode(value)
    case .number(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }
}

public enum FieldInput<Value: Sendable>: Sendable {
  case missing, null
  case value(Value)
}

extension FieldInput: Equatable where Value: Equatable {}

extension FieldInput: Codable where Value: Codable {
  private enum CodingKeys: CodingKey { case state, value }
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(String.self, forKey: .state) {
    case "missing": self = .missing
    case "null": self = .null
    case "value": self = .value(try container.decode(Value.self, forKey: .value))
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .state, in: container, debugDescription: "Unknown field state")
    }
  }
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .missing: try container.encode("missing", forKey: .state)
    case .null: try container.encode("null", forKey: .state)
    case .value(let value):
      try container.encode("value", forKey: .state)
      try container.encode(value, forKey: .value)
    }
  }
}

extension JSONValue {
  public var objectValue: [String: JSONValue]? {
    if case .object(let value) = self { value } else { nil }
  }
  public var arrayValue: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
  public var stringValue: String? { if case .string(let value) = self { value } else { nil } }
  public var integerValue: Int64? { if case .integer(let value) = self { value } else { nil } }
  public var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
  public func at(_ path: [String]) -> JSONValue? {
    var value = self
    for key in path {
      if value == .null { return .null }
      guard let next = value.objectValue?[key] else { return nil }
      value = next
    }
    return value
  }
}

extension KeyedDecodingContainer {
  public func field<Value: Decodable & Sendable>(_ type: Value.Type, forKey key: Key) throws
    -> FieldInput<Value>
  {
    guard contains(key) else { return .missing }
    guard try !decodeNil(forKey: key) else { return .null }
    return .value(try decode(type, forKey: key))
  }
}
