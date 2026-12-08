public import Foundation

public enum LinkMediaTarget: Sendable, Hashable, Codable {
  case photo(Int)
  case video(Int)
}

/// Canonical link AST shared across the app, text renderer, Share Extension, and Safari Action
/// Extension without pulling in accounts, credentials, persistence, or UI frameworks.
public enum LinkTarget: Sendable, Hashable, Codable {
  case home
  case notifications
  case bookmarks
  case settings(page: String?)
  case likes
  case search(query: String?, filter: String?)
  case explore
  case connectPeople
  case newsStory(String)
  case post(id: String, media: LinkMediaTarget?)
  case userID(String)
  case username(String)
  case hashtag(String)
  case cashtag(String)
  case list(String)
  case listMembers(String)
  case listFollowers(String)
  case listDiscovery
  case communities
  case community(String)
  case communityMembers(String)
  case communitySearch(String, query: String?)
  case communityDiscovery
  case messages
  case conversation(String)
  case space(String)
  case broadcast(String)
  case shareCompose
  case shareChat(conversationID: String?)
}

public enum WebLinkParseResult: Sendable, Equatable {
  case target(LinkTarget)
  case externalWeb(URL)
  case unsupported
}

/// Foundation-only URL parser and encoder for X web links and `roost://` deep links.
/// Enforces length, percent-encoding, absence of userinfo, valid ports, and allowed hosts.
public enum LinkGrammar {
  private static let hosts: Set<String> = [
    "x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com",
  ]
  private static let reserved: Set<String> = [
    "i", "intent", "settings", "search", "home", "notifications", "messages", "direct_messages",
    "chat", "login", "logout", "signup", "compose", "explore", "hashtag", "tos", "privacy",
  ]
  private static let reservedChatPaths: Set<String> = ["compose", "settings", "pin"]
  private static let reservedSpacePaths: Set<String> = ["create", "start", "scheduled"]

  /// Parses an HTTP(S) or `roost://` URL into a canonical `WebLinkParseResult`.
  public static func parse(_ url: URL) -> WebLinkParseResult {
    guard url.absoluteString.utf8.count <= 8192,
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = parts.scheme?.lowercased(), parts.user == nil, parts.password == nil
    else { return .unsupported }
    let isWeb = scheme == "http" || scheme == "https"
    guard isWeb || scheme == "roost" else { return .unsupported }
    if isWeb {
      guard SafeTextURL.parse(url.absoluteString) != nil, let host = parts.host else {
        return .unsupported
      }
      if !hosts.contains(host.lowercased())
        || !(parts.port == nil || parts.port == (scheme == "https" ? 443 : 80))
      {
        return .externalWeb(url)
      }
    }
    let encoded = parts.percentEncodedPath.split(separator: "/")
    let path = encoded.compactMap { String($0).removingPercentEncoding }
    guard path.count == encoded.count, path.allSatisfy(validSegment) else { return .unsupported }
    let query = parts.queryItems ?? []
    if scheme == "roost" {
      guard let host = parts.host, parts.port == nil, parts.fragment == nil else {
        return .unsupported
      }
      return parseNative(host.lowercased(), path: path, query: query).map(WebLinkParseResult.target)
        ?? .unsupported
    }
    // A web link reaching here has a supported host and its default port.
    return parseWebPath(path, query: query).map(WebLinkParseResult.target) ?? .externalWeb(url)
  }

  /// Parses only supported X/Twitter HTTP(S) web URLs into a `LinkTarget`.
  public static func parseWeb(_ url: URL) -> LinkTarget? {
    guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
      case .target(let target) = parse(url)
    else { return nil }
    return target
  }

  /// Maps an X/Twitter HTTP(S) web URL to a native `roost://` URL for the Safari Action Extension.
  /// Returns `nil` for non-web links, unsupported hosts/paths, or targets without a Safari handoff.
  public static func openingURL(for url: URL) -> URL? {
    guard let target = parseWeb(url) else { return nil }
    return encodeOpeningNative(target)
  }

  /// Maps an X/Twitter HTTP(S) web URL for live Safari Action Extension execution, rejecting
  /// targets whose live surfaces are currently disabled in `LinkAvailability`.
  public static func liveOpeningURL(for url: URL) -> URL? {
    guard let target = parseWeb(url), LinkAvailability.isLiveAvailable(target) else { return nil }
    return encodeOpeningNative(target)
  }

  /// Encodes a `LinkTarget` into its canonical `roost://` deep link URL.
  public static func encodeNative(_ target: LinkTarget) -> URL? {
    switch target {
    case .home:
      return native("home")
    case .notifications:
      return native("notifications")
    case .bookmarks:
      return native("bookmarks")
    case .settings(let page):
      return native("settings", path: page.map { [$0] } ?? [])
    case .likes:
      return native("likes")
    case .search(let query, let filter):
      var fields: [URLQueryItem] = []
      if let query { fields.append(URLQueryItem(name: "q", value: query)) }
      if let filter { fields.append(URLQueryItem(name: "f", value: filter)) }
      return native("search", fields: fields)
    case .explore:
      return native("explore")
    case .connectPeople:
      return native("connect_people")
    case .newsStory(let id):
      return native("trending", path: [id])
    case .post(let id, let media):
      switch media {
      case .none:
        return native("post", path: [id])
      case .photo(let index):
        return native("post", path: [id, "photo", String(index + 1)])
      case .video(let index):
        return native("post", path: [id, "video", String(index + 1)])
      }
    case .userID(let id):
      return native("user", fields: [URLQueryItem(name: "id", value: id)])
    case .username(let name):
      return native("user", fields: [URLQueryItem(name: "name", value: name.lowercased())])
    case .hashtag(let tag):
      return native("hashtag", fields: [URLQueryItem(name: "text", value: tag)])
    case .cashtag(let tag):
      return native("cashtag", fields: [URLQueryItem(name: "text", value: tag)])
    case .list(let id):
      return native("list", path: [id])
    case .community(let id):
      return native("community", path: [id])
    case .messages:
      return native("messages")
    case .conversation(let id):
      return native("chat", path: [id])
    case .space(let id):
      return native("space", path: [id])
    case .broadcast(let id):
      return native("broadcast", path: [id])
    case .shareCompose:
      return native("share", path: ["compose"])
    case .shareChat(let conversationID):
      if let conversationID, validSegment(conversationID) {
        return native("share", path: ["chat", conversationID])
      }
      return native("share", path: ["chat"])
    case .listMembers, .listFollowers, .listDiscovery, .communities, .communityMembers,
      .communitySearch, .communityDiscovery:
      return nil
    }
  }

  /// Encodes a text entity mention (`id` + `name`) into `roost://user`.
  public static func encodeTextUser(id: String?, name: String) -> URL? {
    let fields = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "name", value: name)]
      .filter { $0.value != nil }
    return native("user", fields: fields)
  }

  /// Builds a canonical public `https://x.com/...` URL whose round-trip parse yields the same
  /// target, or `nil` when the identifier cannot safely form one.
  public static func canonicalWebURL(for target: LinkTarget) -> URL? {
    switch target {
    case .username(let username):
      guard let url = webURL(path: "/" + username),
        case .target(.username(let parsed)) = parse(url),
        parsed == username
      else { return nil }
      return url
    case .post(let id, .none):
      guard let url = webURL(path: "/i/status/\(id)"),
        case .target(.post(let parsed, .none)) = parse(url),
        parsed == id
      else { return nil }
      return url
    case .space(let id):
      guard let url = webURL(path: "/i/spaces/\(id)"),
        case .target(.space(let parsed)) = parse(url),
        parsed == id
      else { return nil }
      return url
    case .broadcast(let id):
      guard let url = webURL(path: "/i/broadcasts/\(id)"),
        case .target(.broadcast(let parsed)) = parse(url),
        parsed == id
      else { return nil }
      return url
    case .messages:
      return URL(string: "https://x.com/messages")
    case .conversation(let id):
      if validSegment(id) {
        return webURL(path: "/messages/\(id)") ?? URL(string: "https://x.com/messages")
      }
      return URL(string: "https://x.com/messages")
    default:
      return nil
    }
  }

  public static func canonicalPostURL(id: String, username: String?) -> URL? {
    let owners = [username.flatMap { $0.isEmpty ? nil : $0 }, "i"].compactMap(\.self)
    // A numeric ID under a valid username or `i` always parses back to itself, so the URL is
    // built directly; anything else takes the full round trip through `parse`.
    if !id.isEmpty, id.utf8.count <= 32, id.utf8.allSatisfy({ (48...57).contains($0) }),
      let owner = owners.first, owner == "i" || validUsername(owner)
    {
      return URL(string: "https://x.com/" + owner + "/status/" + id)
    }
    for owner in owners {
      if let url = webURL(path: "/\(owner)/status/\(id)"),
        case .target(.post(let parsed, .none)) = parse(url),
        parsed == id
      {
        return url
      }
    }
    return nil
  }

  public static func validSegment(_ value: String) -> Bool {
    !value.isEmpty && !value.contains("/") && !value.contains("\\") && value != "." && value != ".."
      && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  public static func validUsername(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 15
      && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
      }
  }

  // MARK: - Private Parsing & Encoding

  private static func encodeOpeningNative(_ target: LinkTarget) -> URL? {
    switch target {
    case .home, .notifications, .bookmarks, .settings(.none), .search, .post, .userID, .username,
      .list, .community, .messages, .conversation, .space, .broadcast:
      return encodeNative(target)
    default:
      return nil
    }
  }

  private static func parseWebPath(_ path: [String], query: [URLQueryItem]) -> LinkTarget? {
    if path.isEmpty { return .home }
    if path.count == 1 {
      switch path[0].lowercased() {
      case "home": return .home
      case "search": return parseSearch(query)
      case "explore": return .explore
      case "notifications": return .notifications
      case "messages", "chat", "direct_messages":
        return parseChatInboxOrConversation(query)
      case "settings": return .settings(page: nil)
      default:
        if !reserved.contains(path[0].lowercased()), validUsername(path[0]) {
          return .username(path[0].lowercased())
        }
        return nil
      }
    }
    if path.count == 2, path[0].lowercased() == "messages" {
      guard !reservedChatPaths.contains(path[1].lowercased()),
        !query.contains(where: { ["recipient_id", "text"].contains($0.name) })
      else { return nil }
      return .conversation(path[1])
    }
    if path[0] == "hashtag", path.count == 2 {
      return .search(query: "#" + path[1], filter: singleton("f", in: query))
    }
    if path[0] == "i" {
      if path.count == 2, path[1] == "connect_people", query.isEmpty {
        return .connectPeople
      }
      if path.count == 2, path[1] == "chat" {
        return parseChatInboxOrConversation(query)
      }
      if path.count == 3, path[1] == "trending", query.isEmpty {
        return .newsStory(path[2])
      }
      if path.count == 4, path[1] == "lists", path[3] == "members" {
        return .listMembers(path[2])
      }
      if path.count == 4, path[1] == "lists", path[3] == "followers" {
        return .listFollowers(path[2])
      }
      if path.count == 4, path[1] == "spaces", path[3] == "peek" {
        guard !reservedSpacePaths.contains(path[2].lowercased()) else { return nil }
        return .space(path[2])
      }
      if path.count == 3, path[1] == "lists" {
        switch path[2] {
        case "suggested": return .listDiscovery
        case "create", "add_member": return nil
        default: break
        }
      }
      if path.count == 2, path[1] == "communities" { return .communities }
      if path.count == 3, path[1] == "communities" {
        switch path[2] {
        case "suggested": return .communityDiscovery
        case "create", "explore", "search": return nil
        default: break
        }
      }
      if path.count == 4, path[1] == "communities" {
        switch path[3] {
        case "members", "moderators": return .communityMembers(path[2])
        case "search":
          let text = singleton("q", in: query)?.trimmingCharacters(in: .whitespacesAndNewlines)
          return .communitySearch(path[2], query: text?.isEmpty == false ? text : nil)
        case "about", "media": return .community(path[2])
        default: return nil
        }
      }
      if path.count == 2, path[1] == "bookmarks" { return .bookmarks }
      if path.count == 3 {
        switch path[1] {
        case "user": return .userID(path[2])
        case "lists": return .list(path[2])
        case "communities": return .community(path[2])
        case "chat":
          guard !reservedChatPaths.contains(path[2].lowercased()) else { return nil }
          return .conversation(path[2])
        case "spaces":
          guard !reservedSpacePaths.contains(path[2].lowercased()) else { return nil }
          return .space(path[2])
        case "broadcasts":
          guard !reservedSpacePaths.contains(path[2].lowercased()) else { return nil }
          return .broadcast(path[2])
        default: break
        }
      }
      if path.count >= 4, path[1] == "web", path[2] == "status" {
        return parsePost(path[3], tail: Array(path.dropFirst(4)))
      }
    }
    if path.count >= 3, ["status", "statuses"].contains(path[1]),
      path[0] == "i" || validUsername(path[0])
    {
      return parsePost(path[2], tail: Array(path.dropFirst(3)))
    }
    return nil
  }

  private static func parseNative(_ host: String, path: [String], query: [URLQueryItem])
    -> LinkTarget?
  {
    switch host {
    case "home":
      return path.isEmpty ? .home : nil
    case "notifications":
      return path.isEmpty ? .notifications : nil
    case "bookmarks":
      return path.isEmpty ? .bookmarks : nil
    case "search":
      guard path.isEmpty else { return nil }
      return parseSearch(query)
    case "explore":
      return path.isEmpty && query.isEmpty ? .explore : nil
    case "connect_people":
      return path.isEmpty && query.isEmpty ? .connectPeople : nil
    case "trending":
      guard path.count == 1, query.isEmpty else { return nil }
      return .newsStory(path[0])
    case "settings":
      if path.isEmpty { return .settings(page: nil) }
      guard path.count == 1, query.isEmpty else { return nil }
      return .settings(page: path[0].lowercased())
    case "likes":
      return path.isEmpty && query.isEmpty ? .likes : nil
    case "messages":
      return path.isEmpty && query.isEmpty ? .messages : nil
    case "share":
      guard query.isEmpty else { return nil }
      if path == ["compose"] { return .shareCompose }
      if path == ["chat"] { return .shareChat(conversationID: nil) }
      if path.count == 2, path[0] == "chat", validSegment(path[1]),
        !reservedChatPaths.contains(path[1].lowercased())
      {
        return .shareChat(conversationID: path[1])
      }
      return nil
    case "chat":
      if path.isEmpty && query.isEmpty { return .messages }
      guard path.count <= 1, path.isEmpty || !query.contains(where: { $0.name == "id" }),
        let id = path.first ?? singleton("id", in: query), validSegment(id),
        !reservedChatPaths.contains(id.lowercased())
      else { return nil }
      return .conversation(id)
    case "space", "broadcast":
      guard path.count <= 1, path.isEmpty || !query.contains(where: { $0.name == "id" }),
        let id = path.first ?? singleton("id", in: query), validSegment(id),
        !reservedSpacePaths.contains(id.lowercased())
      else { return nil }
      return host == "space" ? .space(id) : .broadcast(id)
    case "post", "status":
      guard path.count <= 3, path.isEmpty || !query.contains(where: { $0.name == "id" }),
        let id = path.first ?? singleton("id", in: query), validSegment(id)
      else { return nil }
      return parsePost(id, tail: Array(path.dropFirst()))
    case "user":
      guard path.isEmpty else { return nil }
      if let id = singleton("id", in: query), validSegment(id) {
        return .userID(id)
      }
      guard !query.contains(where: { $0.name == "id" }),
        let name = singleton("name", in: query), validUsername(name)
      else { return nil }
      return .username(name.lowercased())
    case "hashtag", "cashtag":
      guard path.isEmpty, let text = singleton("text", in: query), !text.isEmpty else { return nil }
      return host == "hashtag" ? .hashtag(text) : .cashtag(text)
    case "list", "community":
      guard path.count <= 1, path.isEmpty || !query.contains(where: { $0.name == "id" }),
        let id = path.first ?? singleton("id", in: query), validSegment(id)
      else { return nil }
      return host == "list" ? .list(id) : .community(id)
    default:
      return nil
    }
  }

  private static func parseChatInboxOrConversation(_ query: [URLQueryItem]) -> LinkTarget? {
    guard !query.contains(where: { ["recipient_id", "text"].contains($0.name) }) else { return nil }
    if !query.contains(where: { $0.name == "conversation_id" }) {
      return .messages
    }
    guard let id = singleton("conversation_id", in: query), validSegment(id),
      !reservedChatPaths.contains(id.lowercased())
    else { return nil }
    return .conversation(id)
  }

  private static func parseSearch(_ query: [URLQueryItem]) -> LinkTarget? {
    guard query.filter({ $0.name == "q" }).count <= 1,
      query.filter({ $0.name == "f" }).count <= 1
    else { return nil }
    guard let text = singleton("q", in: query),
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      return query.contains(where: { $0.name == "q" }) ? nil : .search(query: nil, filter: nil)
    }
    return .search(query: text, filter: singleton("f", in: query))
  }

  private static func parsePost(_ id: String, tail: [String]) -> LinkTarget? {
    if tail.isEmpty { return .post(id: id, media: nil) }
    guard tail.count == 2, let index = Int(tail[1]), index > 0 else { return nil }
    switch tail[0] {
    case "photo": return .post(id: id, media: .photo(index - 1))
    case "video": return .post(id: id, media: .video(index - 1))
    default: return nil
    }
  }

  private static func singleton(_ name: String, in fields: [URLQueryItem]) -> String? {
    let items = fields.filter { $0.name == name }
    return items.count == 1 ? items[0].value : nil
  }

  private static func native(_ host: String, path: [String] = [], fields: [URLQueryItem] = [])
    -> URL?
  {
    var parts = URLComponents()
    parts.scheme = "roost"
    parts.host = host
    parts.path = path.isEmpty ? "" : "/" + path.joined(separator: "/")
    parts.queryItems = fields.isEmpty ? nil : fields
    return parts.url
  }

  private static func webURL(path: String) -> URL? {
    var components = URLComponents()
    components.scheme = "https"
    components.host = "x.com"
    components.path = path
    return components.url
  }
}
