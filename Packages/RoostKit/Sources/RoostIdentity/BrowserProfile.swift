public import Foundation

public enum BrowserProfileError: Error, Sendable { case invalidHeader }
public enum UserAgentSource: String, Sendable, Codable { case runtime, fallback }

public struct BrowserProfile: Sendable, Codable, Equatable {
  public let version: Int
  public let userAgent: String
  public let acceptLanguage: String
  public let source: UserAgentSource
  public let capturedAt: Date

  public init(
    version: Int = 1, userAgent: String, acceptLanguage: String, source: UserAgentSource,
    capturedAt: Date = Date()
  ) throws(BrowserProfileError) {
    guard version > 0, !userAgent.isEmpty, userAgent.utf8.count <= 4096,
      acceptLanguage.utf8.count <= 1024,
      [userAgent, acceptLanguage].allSatisfy({ value in
        value.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 32 && $0.value < 127 }
      })
    else {
      throw .invalidHeader
    }
    self.version = version
    self.userAgent = userAgent
    self.acceptLanguage = acceptLanguage
    self.source = source
    self.capturedAt = capturedAt
  }

  public func isFresh(at now: Date, lifetime: TimeInterval) -> Bool {
    let age = now.timeIntervalSince(capturedAt)
    return age >= 0 && age < lifetime
  }

  private enum CodingKeys: CodingKey { case version, userAgent, acceptLanguage, source, capturedAt }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      version: values.decode(Int.self, forKey: .version),
      userAgent: values.decode(String.self, forKey: .userAgent),
      acceptLanguage: values.decode(String.self, forKey: .acceptLanguage),
      source: values.decode(UserAgentSource.self, forKey: .source),
      capturedAt: values.decode(Date.self, forKey: .capturedAt))
  }
}
