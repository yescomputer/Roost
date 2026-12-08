#if DEBUG
  import CryptoKit
  public import Foundation
  import RoostDomain
  import RoostIdentity
  public import RoostNetworking
  import RoostPlatform
  /// Local UI-test rule lists only: answers GitHub's commit, contents and raw file requests for
  /// one built-in repository and fails everything else, so the real pinning and verification
  /// run while nothing leaves the device.
  public nonisolated struct SyntheticRuleListHost: HTTPTransport {
    public static let owner = "roost-synthetic"
    public static let repository = "rules"
    public static let branch = "main"
    public static let path = "muted.txt"
    public static let commit = "5f1d0c3a9b8e7d6c5b4a39281706f5e4d3c2b1a0"
    public static let content = Data("# Synthetic rule list\nkeyboard reading\n".utf8)
    public static let hardLaborContent = Data(#"{"handles":["hardlabor_bot"]}"#.utf8)

    public init() {}

    public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      guard let url = request.url else { throw TransportError.invalidResponse }
      let base = "/\(Self.owner)/\(Self.repository)"
      let body: Data?
      switch (url.host(), url.path(percentEncoded: true), url.query(percentEncoded: true)) {
      case ("api.github.com", "/repos\(base)/commits/\(Self.branch)", nil):
        body = Data(Self.commit.utf8)
      case ("api.github.com", "/repos\(base)/contents/\(Self.path)", "ref=\(Self.commit)"):
        var object = Data("blob \(Self.content.count)\u{0}".utf8)
        object.append(Self.content)
        let sha = Insecure.SHA1.hash(data: object).lowercaseHex
        body = Data(
          #"{"type":"file","path":"\#(Self.path)","size":\#(Self.content.count),"sha":"\#(sha)"}"#
            .utf8)
      case ("raw.githubusercontent.com", "\(base)/\(Self.commit)/\(Self.path)", nil):
        body = Self.content
      case ("hardlabor.ai", "/api/listed", nil):
        body = Self.hardLaborContent
      default:
        body = nil
      }
      guard let body else { return NetworkResponse(url: url, status: 404) }
      guard body.count <= maximumBytes else { throw TransportError.responseTooLarge }
      return NetworkResponse(url: url, status: 200, body: body)
    }
  }
#endif
