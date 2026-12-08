#if DEBUG
  public import Foundation

  /// Opt-in certificate tests use an untrusted loopback server, never a remote login page.
  public nonisolated enum LocalTLSValidation {
    public enum Page: String, Sendable { case login, challenge }

    public static func port(
      for page: Page, arguments: [String] = DevelopmentLaunchArguments.current
    ) -> UInt16? {
      guard arguments.contains("--roost-synthetic-timelines"),
        let namespace = value("--roost-ui-test", in: arguments),
        UUID(uuidString: namespace) != nil,
        let value = value("--roost-tls-" + page.rawValue, in: arguments),
        let port = UInt16(value), port > 0
      else { return nil }
      return port
    }

    public static func url(for page: Page, port: UInt16) -> URL {
      URL(string: "https://127.0.0.1:\(port)/\(page.rawValue)")!
    }

    private static func value(_ key: String, in arguments: [String]) -> String? {
      let indices = arguments.indices.filter { arguments[$0] == key }
      guard indices.count == 1, let index = indices.first, index + 1 < arguments.count else {
        return nil
      }
      return arguments[index + 1]
    }
  }
#endif
