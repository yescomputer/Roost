public import Foundation
public import RoostIdentity

public enum Redactor {
  public static let replacement = "[redacted]"
  private static let sensitiveKeys: Set<String> = [
    "authorization", "cookie", "setcookie", "xcsrftoken", "ct0", "authtoken", "token",
    "accesstoken", "refreshtoken", "secret", "password", "privatekey", "apikey",
    "oauthsignature", "oauthtoken", "oauthtokensecret", "body", "text", "fulltext",
    "message", "content", "payload", "exceptionreason", "userid", "postid", "conversationid",
  ]

  public static func isSensitive(key: String) -> Bool {
    let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
    return sensitiveKeys.contains(normalized)
      || normalized.hasSuffix("token") || normalized.hasSuffix("secret")
      || normalized.hasSuffix("password") || normalized.hasSuffix("privatekey")
  }

  /// Arbitrary strings may contain private content even under unfamiliar keys.
  /// Diagnostic export therefore preserves structure and numbers, not string payloads.
  public static func redact(_ value: JSONValue) -> JSONValue {
    switch value {
    case .object(let object):
      return .object(
        Dictionary(
          uniqueKeysWithValues: object.map { key, value in
            (key, isSensitive(key: key) ? .string(replacement) : redact(value))
          }))
    case .array(let array): return .array(array.map(redact))
    case .string: return .string(replacement)
    default: return value
    }
  }

  public static func redact(data: Data) throws -> Data {
    let value = try JSONValue.parse(data)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(redact(value))
  }

  /// URL paths, queries and fragments can all embed credentials or private identities.
  public static func redact(url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = components.scheme?.lowercased(), ["https", "wss"].contains(scheme),
      components.host != nil
    else { return replacement }
    components.user = nil
    components.password = nil
    components.path = ""
    components.query = nil
    components.fragment = nil
    return components.string ?? replacement
  }
}
