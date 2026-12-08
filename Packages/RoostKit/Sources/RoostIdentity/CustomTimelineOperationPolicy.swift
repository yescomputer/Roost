public import Foundation

/// Single read-only GraphQL admission policy shared by interactive request sniffing, persistence
/// validation, and `RequestPipeline`'s execution gate.
public enum CustomTimelineOperationPolicy {
  public static let contractID = "CUSTOM-TIMELINE-READ"

  private static let forbiddenMutationWords: Set<String> = [
    "create", "delete", "destroy", "update", "put", "add", "remove", "join", "leave",
    "subscribe", "unsubscribe", "favorite", "unfavorite", "retweet", "unretweet", "unbookmark",
    "pin", "unpin", "mute", "unmute", "block", "unblock", "moderate", "unmoderate", "vote",
    "send", "upload", "report", "revoke", "change", "feedback", "logout", "login", "password",
    "twofactor",
  ]

  private static let forbiddenLeadingVerbs: Set<String> = [
    "edit", "set", "clear", "mark", "post", "request",
  ]

  private static let auxiliaryNonTimelineNames: Set<String> = [
    "SensitiveMediaSettingsQuery", "NotificationSettingsModalQuery", "SearchSafetyReadonly",
    "SupportedLanguages", "ExploreLocations", "SnoozeTagsSheetQuery",
    "PinnedTimelinesManagementSheetQuery", "ConversationControlsQuery",
    "fetchDownloadSettingAllowedQuery", "TweetActivityQuery", "AboutAccountQuery",
    "FriendshipLookup",
  ]

  public static func parseGraphQLReadURL(_ url: URL) -> (
    operationID: String, operationName: String
  )? {
    guard url.absoluteString.utf8.count <= 65_536,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https",
      parts.host?.lowercased() == "x.com",
      parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil
    else { return nil }
    let segments = parts.path.split(separator: "/", omittingEmptySubsequences: true)
    guard segments.count == 5,
      segments[0] == "i", segments[1] == "api", segments[2] == "graphql"
    else { return nil }
    let operationID = String(segments[3])
    let operationName = String(segments[4])
    guard isPermittedReadOperation(id: operationID, name: operationName) else { return nil }
    return (operationID, operationName)
  }

  public static func baseURL(operationID: String, operationName: String) -> URL? {
    guard isPermittedReadOperation(id: operationID, name: operationName) else { return nil }
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = "x.com"
    parts.path = "/i/api/graphql/\(operationID)/\(operationName)"
    return parts.url
  }

  public static func isPermittedReadOperation(id: String, name: String) -> Bool {
    guard isValidOperationID(id), isValidOperationName(name),
      !auxiliaryNonTimelineNames.contains(name)
    else { return false }
    let words = splitWords(name)
    guard let first = words.first else { return false }
    if forbiddenLeadingVerbs.contains(first) { return false }
    return !words.contains(where: { forbiddenMutationWords.contains($0) })
  }

  public static func isValidOperationID(_ id: String) -> Bool {
    let bytes = Array(id.utf8)
    guard (1...64).contains(bytes.count) else { return false }
    return bytes.allSatisfy { byte in
      (0x30...0x39).contains(byte)
        || (0x41...0x5A).contains(byte)
        || (0x61...0x7A).contains(byte)
        || byte == 0x2D || byte == 0x5F
    }
  }

  public static func isValidOperationName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard let first = bytes.first, (1...96).contains(bytes.count),
      (0x41...0x5A).contains(first) || (0x61...0x7A).contains(first)
    else { return false }
    return bytes.allSatisfy { byte in
      (0x30...0x39).contains(byte)
        || (0x41...0x5A).contains(byte)
        || (0x61...0x7A).contains(byte)
        || byte == 0x5F
    }
  }

  public static func splitWords(_ identifier: String) -> [String] {
    var words: [String] = []
    var current: [Character] = []
    let chars = Array(identifier)
    for index in chars.indices {
      let char = chars[index]
      if char == "_" || char == "-" {
        if !current.isEmpty {
          words.append(String(current).lowercased())
          current.removeAll(keepingCapacity: true)
        }
        continue
      }
      if char.isUppercase, !current.isEmpty {
        let prevUpper = chars[index - 1].isUppercase
        let nextLower = (index + 1 < chars.count) && chars[index + 1].isLowercase
        if !prevUpper || nextLower {
          words.append(String(current).lowercased())
          current.removeAll(keepingCapacity: true)
        }
      }
      current.append(char)
    }
    if !current.isEmpty {
      words.append(String(current).lowercased())
    }
    return words
  }
}
