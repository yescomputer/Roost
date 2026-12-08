public import Foundation

/// Strict HTTP(S) URL validator that rejects userinfo, invalid ports, whitespace/control chars,
/// and percent-encoded hostnames. Shared across text rendering, protocol normalization, and links.
public enum SafeTextURL {
  public static func parse(_ value: String?) -> URL? {
    guard let value, let url = URL(string: value),
      let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = c.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
      c.port.map({ (1...65535).contains($0) }) ?? true,
      !host.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.contains($0)
          || CharacterSet.controlCharacters.contains($0)
      }),
      !host.contains("%")
    else { return nil }
    return url
  }
}
