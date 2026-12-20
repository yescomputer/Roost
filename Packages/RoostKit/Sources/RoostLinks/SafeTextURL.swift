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

  /// Only for user-facing web navigation and sharing. Never rewrite transport or media URLs.
  /// Keep the original bytes of every retained field, including duplicate keys and literal "+".
  public static func removingTracking(from url: URL) -> URL {
    let raw = url.absoluteString
    guard let query = raw.firstIndex(of: "?"), url.baseURL == nil,
      ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
      url.host != nil, url.user == nil, url.password == nil
    else { return url }
    let end = raw.firstIndex(of: "#") ?? raw.endIndex
    guard query < end else { return url }
    let fields = raw[raw.index(after: query)..<end].split(
      separator: "&", omittingEmptySubsequences: false)
    var kept: [Substring] = []
    for field in fields {
      guard let name = field.prefix(while: { $0 != "=" }).removingPercentEncoding?.lowercased()
      else { return url }
      // A signature can cover the entire query, including otherwise removable tracking fields.
      if name.hasPrefix("x-amz-") || name.hasPrefix("x-goog-") || name.contains("signature")
        || [
          "sig", "sign", "hmac", "token", "access_token", "auth", "policy", "key-pair-id",
          "expires", "hash", "jwt",
        ].contains(name)
      {
        return url
      }
      if name.hasPrefix("utm_") || ["fbclid", "gclid", "twclid", "msclkid", "dclid"].contains(name)
      {
        continue
      }
      kept.append(field)
    }
    guard kept.count != fields.count else { return url }
    let suffix = kept.isEmpty ? "" : "?" + kept.joined(separator: "&")
    return URL(
      string: String(raw[..<query]) + suffix + raw[end...], encodingInvalidCharacters: false)
      ?? url
  }
}
