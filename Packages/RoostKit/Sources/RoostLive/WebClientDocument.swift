public import Foundation
public import RoostDomain
import RoostIdentity

/// Signed-in user identity parsed from X's home document initial state.
public struct WebClientSessionIdentity: Sendable, Equatable {
  public let userID: String
  public let displayName: String?
  public let username: String?

  public init(userID: String, displayName: String? = nil, username: String? = nil) {
    self.userID = userID
    self.displayName = displayName
    self.username = username
  }
}

/// Reads web client material out of X's pages. Pure functions over untrusted text: each
/// accepts exactly one unambiguous candidate and reports what it could not find.
public enum WebClientDocument {
  static let scriptPattern =
    #"https://abs\.twimg\.com/responsive-web/client-web(?:-legacy)?/main\.[0-9a-f]{6,}a?\.js"#
  static let entryClientPattern =
    #"https://abs\.twimg\.com/x-web/x-web/entry-client[A-Za-z0-9_-]*\.js"#
  static let ondemandPattern =
    #"https://abs\.twimg\.com/responsive-web/client-web(?:-legacy)?/ondemand\.s\.[0-9a-f]{6,}a\.js"#
  static let bearerPattern = #"(["`])Bearer (AAAAAAAAAAAAAAAAAAAAA[A-Za-z0-9%]{20,200})\1"#

  /// The `x-web` client entry script (`entry-client*.js`), when served instead of `responsive-web`.
  public static func entryClientScript(in page: String) throws(WebClientMaterialError) -> URL {
    let found = Set(matches(entryClientPattern, in: page, group: 0))
    guard found.count <= 1 else { throw .ambiguousScript }
    guard let text = found.first, let url = URL(string: text) else { throw .missingScript }
    return url
  }

  /// The main script of the web client, named by the home page. Prefers `responsive-web`
  /// `main.*.js` and falls back to `x-web` `entry-client*.js` when only the newer layout appears.
  public static func mainScript(in page: String) throws(WebClientMaterialError) -> URL {
    let found = Set(matches(scriptPattern, in: page, group: 0))
    guard found.count <= 1 else { throw .ambiguousScript }
    if let text = found.first, let url = URL(string: text) { return url }
    return try entryClientScript(in: page)
  }

  /// The on-demand script the home page names; it carries the transaction key-byte indices used by
  /// `x-client-transaction-id` (plan decision D3).
  public static func ondemandScript(in page: String) throws(WebClientMaterialError) -> URL {
    let found = Set(matches(ondemandPattern, in: page, group: 0))
    guard found.count <= 1 else { throw .ambiguousScript }
    if let text = found.first, let url = URL(string: text) { return url }
    // The initial document names dynamic chunks in webpack's name and content-hash maps.
    // The script tag is only added while loading the chunk, then removed. Resolve the single
    // observed chunk from these maps; never pin a deployment's ID or hash in the app.
    let chunks = Set(
      matches(
        #"["']?(\d+)["']?\s*:\s*["']ondemand\.s["']"#,
        in: page, group: 1))
    guard chunks.count <= 1 else { throw .ambiguousScript }
    guard let chunk = chunks.first else { throw .missingScript }
    let pattern = #"(?:^|[,{])\s*["']?"# + chunk + #"["']?\s*:\s*["']([0-9a-f]{6,})["']"#
    let hashes = Set(matches(pattern, in: page, group: 1))
    guard hashes.count <= 1 else { throw .ambiguousScript }
    guard let hash = hashes.first else { throw .missingScript }
    return try mainScript(in: page).deletingLastPathComponent()
      .appendingPathComponent("ondemand.s.\(hash)a.js")
  }

  /// Resolves the script that supplies transaction key-byte indices: `ondemand.s.*.js` when
  /// present, or `x-web`'s `entry-client*.js` when X serves the newer entry layout.
  public static func transactionScript(in page: String) throws(WebClientMaterialError) -> URL {
    do {
      return try ondemandScript(in: page)
    } catch .missingScript {
      return try entryClientScript(in: page)
    }
  }

  /// Extracts a dynamically imported transaction preload module referenced by an `x-web`
  /// `entry-client*.js` bundle (`"x-botox-client-transaction-id", preload(){ loader() }`).
  /// Only same-origin `https://abs.twimg.com` module URLs are accepted.
  public static func transactionModuleURL(in entryScript: String, base: URL)
    throws(WebClientMaterialError) -> URL?
  {
    let preloadPattern =
      #"["'`]x-botox-client-transaction-id["'`]\s*,\s*preload\(\)\s*\{\s*([A-Za-z_$][\w$]*)\("#
    let loaders = Set(matches(preloadPattern, in: entryScript, group: 1))
    guard loaders.count <= 1 else { throw .ambiguousScript }
    guard let loader = loaders.first else { return nil }
    let escaped = NSRegularExpression.escapedPattern(for: loader)
    let definitionPattern =
      #"(?:function\s+"# + escaped + #"|\b"# + escaped
      + #"\s*=\s*(?:async\s*)?)\(\)\s*(?:=>\s*)?\{?[^{}]{0,400}?\bimport\(\s*["'`]([^"'`\s]+)["'`]\s*\)"#
    let imports = Set(matches(definitionPattern, in: entryScript, group: 1))
    guard imports.count <= 1 else { throw .ambiguousScript }
    guard let relative = imports.first,
      let resolved = URL(string: relative, relativeTo: base)?.absoluteURL,
      resolved.scheme?.lowercased() == "https",
      resolved.host?.lowercased() == "abs.twimg.com"
    else { throw .missingScript }
    return resolved
  }

  enum StartupBundle: String {
    case main = "startup"
    case dynamic = "startup-dynamic"
  }

  /// A split x-web entry imports its startup bundle alongside vendor and dynamic chunks.
  /// Only the single, direct sibling module is eligible. Never traverse arbitrary imports.
  static func startupScript(_ bundle: StartupBundle, in entry: String, base: URL)
    throws(WebClientMaterialError) -> URL?
  {
    guard matches("^" + entryClientPattern + "$", in: base.absoluteString, group: 0).first != nil
    else { return nil }
    let pattern =
      #"\bimport\s*\{[^{};]*\}\s*from\s*(["'])\./(assets/\#(bundle.rawValue)-[a-f0-9]{6,64}\.js)\1"#
    let paths = Set(matches(pattern, in: entry, group: 2))
    guard paths.count <= 1 else { throw .ambiguousScript }
    return paths.first.map { base.deletingLastPathComponent().appendingPathComponent($0) }
  }

  /// In split bundles the header middleware and its lazy default import live together.
  /// Limit selection to the middleware's own import, never arbitrary scripts elsewhere.
  static func middlewareScript(in source: String, base: URL) throws(WebClientMaterialError) -> URL {
    let pattern =
      #"import\((["'`])\./([a-f0-9]{6,64}\.js)\1\)\.then\((\w+)=>\3\.default\(\)\)"#
      + #"(?=(?:(?!import\()[\s\S]){0,1500}\.set\(["'`]x-client-transaction-id["'`],)"#
    let paths = Set(matches(pattern, in: source, group: 2))
    guard paths.count <= 1 else { throw .ambiguousScript }
    guard let path = paths.first else { throw .missingScript }
    return base.deletingLastPathComponent().appendingPathComponent(path)
  }

  /// Whether a saved value still has the shape `bearer(in:)` accepts.
  static func isBearer(_ value: String) -> Bool {
    value.wholeMatch(of: /AAAAAAAAAAAAAAAAAAAAA[A-Za-z0-9%]{20,200}/) != nil
  }

  /// The token the web client's script sends; kept only by `WebScriptFacts`.
  public static func bearer(in script: String) throws(WebClientMaterialError) -> String {
    let found = Set(matches(bearerPattern, in: script, group: 2))
    guard found.count <= 1 else { throw .ambiguousBearer }
    guard let token = found.first else { throw .missingBearer }
    return token
  }

  /// The signed-in user from the page's initial state (`session.user_id`), read as JSON rather
  /// than by pattern, so a user ID elsewhere in the state cannot be mistaken for the session's.
  public static func sessionUserID(in page: String) -> String? {
    sessionIdentity(in: page)?.userID
  }

  /// The signed-in user ID together with its display name and `@username` when present in
  /// `window.__INITIAL_STATE__.entities.users.entities[session.user_id]`.
  public static func sessionIdentity(in page: String) -> WebClientSessionIdentity? {
    guard let state = initialState(in: page),
      let id = state.at(["session", "user_id"])?.stringValue,
      !id.isEmpty, id.utf8.count <= 32, id.allSatisfy(\.isASCII), id.allSatisfy(\.isNumber)
    else { return nil }
    let user = state.at(["entities", "users", "entities", id])
    let name = user?.at(["name"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    let handle = user?.at(["screen_name"])?.stringValue?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
    return WebClientSessionIdentity(
      userID: id,
      displayName: name?.isEmpty == false ? name : nil,
      username: handle?.isEmpty == false ? handle : nil)
  }

  /// The page's `window.__INITIAL_STATE__` object, parsed as JSON; nil when absent or malformed.
  static func initialState(in page: String) -> JSONValue? {
    guard let marker = page.range(of: "window.__INITIAL_STATE__="),
      let object = balancedObject(in: page[marker.upperBound...])
    else { return nil }
    return try? JSONValue.parse(Data(object.utf8))
  }

  /// The signed-in account's feature configuration from the page's initial state
  /// (`featureSwitch.user.config`), which X serves with every home page.
  public static func featureConfig(in page: String) -> ComposeFeatureConfig? {
    initialState(in: page).flatMap { ComposeFeatureConfig(settings: $0) }
  }

  static func matches(_ pattern: String, in text: String, group: Int) -> [String] {
    guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return expression.matches(in: text, range: range).compactMap {
      Range($0.range(at: group), in: text).map { String(text[$0]) }
    }
  }

  /// The JSON object starting at the first `{`, ending at its matching brace; strings and
  /// escapes are respected. Nil if it does not close within a bounded length.
  private static func balancedObject(in text: Substring) -> String? {
    guard let start = text.firstIndex(of: "{") else { return nil }
    var depth = 0
    var inString = false
    var escaped = false
    var index = start
    var scanned = 0
    while index < text.endIndex, scanned < 8 * 1024 * 1024 {
      let character = text[index]
      if inString {
        if escaped {
          escaped = false
        } else if character == "\\" {
          escaped = true
        } else if character == "\"" {
          inString = false
        }
      } else if character == "\"" {
        inString = true
      } else if character == "{" {
        depth += 1
      } else if character == "}" {
        depth -= 1
        if depth == 0 { return String(text[start...index]) }
      }
      index = text.index(after: index)
      scanned += 1
    }
    return nil
  }
}
