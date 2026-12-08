public import Foundation
public import RoostContracts
public import RoostIdentity

public enum EncodingError: Error, Sendable {
  case invalidURL, invalidObject, malformedPercentEncoding, duplicateParameter, invalidHeader,
    invalidBoundary
}

public struct FormField: Sendable, Equatable {
  public let name: String
  public let value: String
  public init(_ name: String, _ value: String) {
    self.name = name
    self.value = value
  }
}

public enum PercentEncoding {
  private static let hex = Array("0123456789ABCDEF".utf8)
  public static func encode(_ value: String, form: Bool = false) -> String {
    var bytes: [UInt8] = []
    for byte in value.utf8 {
      switch byte {
      case 65...90, 97...122, 48...57, 45, 46, 95, 126: bytes.append(byte)
      case 32 where form: bytes.append(43)
      default: bytes.append(contentsOf: [37, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
      }
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  public static func decode(_ value: String, form: Bool = false) throws(EncodingError) -> String {
    let input = Array(value.utf8)
    var output: [UInt8] = []
    var index = 0
    func digit(_ byte: UInt8) -> UInt8? {
      switch byte {
      case 48...57: byte - 48
      case 65...70: byte - 55
      case 97...102: byte - 87
      default: nil
      }
    }
    while index < input.count {
      if input[index] == 37 {
        guard index + 2 < input.count, let high = digit(input[index + 1]),
          let low = digit(input[index + 2])
        else { throw .malformedPercentEncoding }
        output.append(high * 16 + low)
        index += 3
      } else {
        output.append(form && input[index] == 43 ? 32 : input[index])
        index += 1
      }
    }
    guard let result = String(bytes: output, encoding: .utf8) else {
      throw .malformedPercentEncoding
    }
    return result
  }
}

public enum FormEncoder {
  public static func encode(_ fields: [FormField]) -> Data {
    Data(
      fields.map {
        PercentEncoding.encode($0.name, form: true) + "="
          + PercentEncoding.encode($0.value, form: true)
      }.joined(separator: "&").utf8)
  }

  public static func decode(_ value: String) throws -> [FormField] {
    try value.split(separator: "&", omittingEmptySubsequences: true).map { segment in
      let pair = segment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      return try FormField(
        PercentEncoding.decode(String(pair[0]), form: true),
        PercentEncoding.decode(pair.count > 1 ? String(pair[1]) : "", form: true))
    }
  }
}

public struct GraphQLPayload: Sendable {
  public let variables: [String: JSONValue]
  public let features: [String: JSONValue]?
  public let fieldToggles: [String: JSONValue]?
  public let extraFields: [String: JSONValue]

  public init<Variables: Encodable & Sendable>(
    variables: Variables, features: [String: JSONValue]? = nil,
    fieldToggles: [String: JSONValue]? = nil,
    extraFields: [String: JSONValue] = [:]
  ) throws {
    let encoder = JSONEncoder()
    guard
      case .object(let object) = try JSONDecoder().decode(
        JSONValue.self, from: encoder.encode(variables)),
      Set(extraFields.keys).isDisjoint(with: ["variables", "features", "fieldToggles"])
    else { throw EncodingError.invalidObject }
    self.variables = object
    self.features = features
    self.fieldToggles = fieldToggles
    self.extraFields = extraFields
  }

  /// Variables that are already JSON values are taken as they are, without an encode and
  /// decode round trip.
  public init(
    variables: [String: JSONValue], features: [String: JSONValue]? = nil,
    fieldToggles: [String: JSONValue]? = nil,
    extraFields: [String: JSONValue] = [:]
  ) throws {
    guard Set(extraFields.keys).isDisjoint(with: ["variables", "features", "fieldToggles"]) else {
      throw EncodingError.invalidObject
    }
    self.variables = variables
    self.features = features
    self.fieldToggles = fieldToggles
    self.extraFields = extraFields
  }
}

/// Encodes GraphQL requests according to each endpoint's exact wire framing (`.getJSON`,
/// `.postObject`, or `.postJSONString`). Encodings are not interchangeable across endpoints;
/// JSON string-wrapped fields, nested JSON objects and query parameters stay bound to the endpoint
/// contract and reject duplicate query keys or non-HTTPS targets.
public enum GraphQLEncoder {
  private static func json(_ value: JSONValue) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }

  public static func encode(url: URL, payload: GraphQLPayload, encoding: RequestEncoding) throws
    -> URLRequest
  {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == "https",
      components.host != nil, components.user == nil, components.password == nil,
      components.fragment == nil
    else { throw EncodingError.invalidURL }
    var fields = payload.extraFields
    fields["variables"] = .object(payload.variables)
    if let features = payload.features { fields["features"] = .object(features) }
    if let toggles = payload.fieldToggles { fields["fieldToggles"] = .object(toggles) }
    var request = URLRequest(url: url)
    switch encoding {
    case .getJSON:
      guard payload.extraFields.isEmpty else { throw EncodingError.invalidObject }
      let reserved = Set(fields.keys)
      let existing = components.percentEncodedQuery ?? ""
      let existingNames = try FormEncoder.decode(existing).map(\.name)
      guard Set(existingNames).isDisjoint(with: reserved) else {
        throw EncodingError.duplicateParameter
      }
      let parameters = try fields.keys.sorted().map { key in
        PercentEncoding.encode(key) + "="
          + PercentEncoding.encode(String(decoding: try json(fields[key] ?? .null), as: UTF8.self))
      }
      components.percentEncodedQuery = ([existing].filter { !$0.isEmpty } + parameters).joined(
        separator: "&")
      guard let finalURL = components.url else { throw EncodingError.invalidURL }
      request.url = finalURL
      request.httpMethod = "GET"
    case .postObject, .postJSONString:
      if encoding == .postJSONString {
        for key in ["variables", "features", "fieldToggles"] {
          if let value = fields[key] {
            fields[key] = .string(String(decoding: try json(value), as: UTF8.self))
          }
        }
      }
      request.httpMethod = "POST"
      request.httpBody = try json(.object(fields))
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    default: throw EncodingError.invalidObject
    }
    return request
  }
}

public struct MultipartPart: Sendable {
  public let name: String
  public let filename: String?
  public let contentType: String?
  public let data: Data
  public init(name: String, filename: String? = nil, contentType: String? = nil, data: Data) {
    self.name = name
    self.filename = filename
    self.contentType = contentType
    self.data = data
  }
}

public enum MultipartEncoder {
  /// For small bodies. Upload segments use files and a bounded chunk writer in RoostMedia.
  public static func encode(_ parts: [MultipartPart], boundary: String) throws -> Data {
    guard !boundary.isEmpty, boundary.utf8.count <= 70,
      boundary.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
      })
    else { throw EncodingError.invalidBoundary }
    var output = Data()
    for part in parts {
      let values = [part.name, part.filename, part.contentType].compactMap { $0 }
      guard
        values.allSatisfy({
          !$0.isEmpty
            && $0.unicodeScalars.allSatisfy {
              $0.value >= 32 && $0.value != 127 && $0 != "\"" && $0 != "\\"
            }
        })
      else { throw EncodingError.invalidHeader }
      guard part.data.range(of: Data(("--" + boundary).utf8)) == nil else {
        throw EncodingError.invalidBoundary
      }
      var header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(part.name)\""
      if let filename = part.filename { header += "; filename=\"\(filename)\"" }
      header += "\r\n"
      if let contentType = part.contentType { header += "Content-Type: \(contentType)\r\n" }
      output.append(Data((header + "\r\n").utf8))
      output.append(part.data)
      output.append(Data("\r\n".utf8))
    }
    output.append(Data("--\(boundary)--\r\n".utf8))
    return output
  }
}
