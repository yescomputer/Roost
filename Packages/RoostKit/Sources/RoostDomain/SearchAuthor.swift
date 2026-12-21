public import Foundation

/// The account a post search is limited to, as a removable scope beside the search field. The
/// name and picture only help the person see who it is; the query uses the username alone, so
/// two accounts with one name search differently.
public nonisolated struct SearchAuthor: Sendable, Hashable, Codable {
  /// Without the leading @, in the case the account's profile gave it.
  public let username: String
  public let name: String
  public let avatar: URL?

  /// Nil when `username` is not a username search can name, so a profile without one never
  /// offers a search that would quietly cover all of X instead.
  public init?(username: String?, name: String, avatar: URL?) {
    guard let username, let valid = Self.username(username) else { return nil }
    self.username = valid
    self.name = name
    self.avatar = avatar
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let raw = try container.decode(String.self, forKey: .username)
    guard let username = Self.username(raw) else {
      throw DecodingError.dataCorruptedError(
        forKey: .username, in: container, debugDescription: "Not a username search can name")
    }
    self.username = username
    name = try container.decode(String.self, forKey: .name)
    avatar = try container.decodeIfPresent(URL.self, forKey: .avatar)
  }

  /// The username in `token`, without the @ people write before it, when it is one X search
  /// accepts after `from:`, `to:` or `@`: 1 to 15 ASCII letters, digits or underscores.
  public static func username(_ token: String) -> String? {
    let value = token.hasPrefix("@") ? token.dropFirst() : Substring(token)
    guard (1...15).contains(value.utf8.count),
      value.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
      })
    else { return nil }
    return String(value)
  }

  /// The search operator this scope adds.
  public var condition: String { "from:" + username }

  /// The raw query for the person's `keywords` within this author's posts. Empty keywords search
  /// all of the author's posts. The keywords are sent as written: the author is added in front
  /// unless the keywords already name the same author as a plain top-level `from:`, and
  /// keywords with a top-level `OR` are grouped so the author still applies to every branch.
  /// A `from:` inside quotes, inside a group or negated is the person's own text and changes
  /// nothing.
  public func query(keywords: String) -> String {
    let text = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return condition }
    let scan = Scan(text)
    let alternatives = scan.plainTokens.contains("OR")
    if !alternatives, scan.plainTokens.contains(where: names) { return text }
    if alternatives, scan.balanced { return condition + " (" + text + ")" }
    return condition + " " + text
  }

  /// Whether `token` is `from:` this author, with or without the @.
  private func names(_ token: String) -> Bool {
    guard token.count > 5, token.prefix(5).lowercased() == "from:",
      let named = Self.username(String(token.dropFirst(5)))
    else { return false }
    return named.caseInsensitiveCompare(username) == .orderedSame
  }

  /// The words of a raw query outside quotes and groups, and whether its quotes and groups close.
  private struct Scan {
    private(set) var plainTokens: [String] = []
    private(set) var balanced = true

    init(_ text: String) {
      var depth = 0
      var quoted = false
      var escaped = false
      var token = ""
      var plain = true
      func finish() {
        if !token.isEmpty, plain { plainTokens.append(token) }
        token = ""
        plain = depth == 0
      }
      plain = true
      for character in text {
        if quoted {
          token.append(character)
          if escaped {
            escaped = false
          } else if character == "\\" {
            escaped = true
          } else if character == "\"" {
            quoted = false
          }
          continue
        }
        if character.isWhitespace {
          finish()
          continue
        }
        switch character {
        case "\"":
          quoted = true
          plain = false
        case "(":
          depth += 1
          plain = false
        case ")":
          if depth == 0 { balanced = false } else { depth -= 1 }
          plain = false
        default: break
        }
        token.append(character)
      }
      finish()
      if quoted || depth != 0 { balanced = false }
    }
  }
}
