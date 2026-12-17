public import Foundation
public import RoostIdentity

public enum TransportFailure: String, Sendable {
  case timeout, tls, tlsClosed, offline, nameResolution, connection, invalidResponse, tooLarge,
    cancelled
  /// No usable network path, or no name resolution on it. The device's path has to change
  /// before the same read can succeed; the account, its Cookies and its material are not at fault.
  public var awaitsNetworkPath: Bool { self == .offline || self == .nameResolution }
}
/// One step in a GraphQL error path. Object keys (`.field("0")`) and array offsets (`.index(0)`)
/// remain distinct so exact-path tolerance rules cannot confuse string keys with array indices.
public enum ResponsePathComponent: Sendable, Hashable {
  case field(String)
  case index(Int64)
}
public struct ServiceError: Sendable, Equatable {
  public let code: Int?
  public let path: [ResponsePathComponent]
  /// False when the wire `path` contained malformed components; invalid paths record a decode issue
  /// and can never satisfy a `ToleratedServiceError` rule.
  public let pathIsValid: Bool
  /// Only use this projection when a contract intentionally matches fields across array items.
  public var fieldPath: [String] {
    path.compactMap { if case .field(let name) = $0 { name } else { nil } }
  }
  public init(code: Int?, path: [ResponsePathComponent] = [], pathIsValid: Bool = true) {
    self.code = code
    self.path = path
    self.pathIsValid = pathIsValid
  }
}
/// A partial error a write can carry while X still confirms the change: one error code on one
/// presentation field of what X echoes back (for example code 214 on a pinned list's banner).
public struct ToleratedServiceError: Sendable, Hashable {
  public let code: Int
  public let field: String
  public let path: [ResponsePathComponent]?
  public init(code: Int, field: String) {
    self.code = code
    self.field = field
    self.path = nil
  }
  public init(code: Int, path: [ResponsePathComponent]) {
    self.code = code
    self.field = ""
    self.path = path
  }
  public func matches(_ error: ServiceError) -> Bool {
    error.pathIsValid && error.code == code
      && (path.map { error.path == $0 } ?? error.path.contains(.field(field)))
  }
}
/// Structured failure and diagnostic envelope that keeps HTTP status, transport failures,
/// service-level error codes, decode issues and auth context separate. Unreviewed service codes
/// are never silently conflated with session expiration or material invalidation.
public struct ErrorEnvelope: Sendable, Equatable {
  public let transportStatus: Int?
  public let transportFailure: TransportFailure?
  public let serviceErrors: [ServiceError]
  public let decodeIssues: [DecodeIssue]
  public let authMode: AuthMode
  public let credentialRevision: UInt64?
  public let partialData: Bool
  public init(
    transportStatus: Int?, transportFailure: TransportFailure?, serviceErrors: [ServiceError],
    decodeIssues: [DecodeIssue], authMode: AuthMode, credentialRevision: UInt64?,
    partialData: Bool
  ) {
    self.transportStatus = transportStatus
    self.transportFailure = transportFailure
    self.serviceErrors = serviceErrors
    self.decodeIssues = decodeIssues
    self.authMode = authMode
    self.credentialRevision = credentialRevision
    self.partialData = partialData
  }
}

/// A response marker for an interactive human-verification page. Cloudflare documents
/// `cf-mitigated: challenge` on every challenge page type; whether X endpoints send it remains a
/// candidate until a probe records it.
public struct ChallengeDetection: Sendable, Equatable {
  public let header: String
  public let value: String
  private var accountCheckpoint = false
  public init(header: String, value: String) {
    self.header = header.lowercased()
    self.value = value.lowercased()
  }
  public static let cloudflare = ChallengeDetection(header: "cf-mitigated", value: "challenge")
  /// X-WEB-03 can redirect a signed-in home request to X's account-confirmation document.
  /// This policy is used only for that document, never to infer a JSON endpoint's auth state.
  public static let xWebDocument: ChallengeDetection = {
    var detection = cloudflare
    detection.accountCheckpoint = true
    return detection
  }()
  public func matches(_ response: NetworkResponse) -> Bool {
    if accountCheckpoint, (200..<300).contains(response.status),
      response.url.scheme?.lowercased() == "https", response.url.host?.lowercased() == "x.com",
      response.url.port == nil || response.url.port == 443,
      response.url.user == nil, response.url.password == nil,
      URLComponents(url: response.url, resolvingAgainstBaseURL: false)?.percentEncodedPath
        == "/account/access"
    {
      return true
    }
    guard let field = response.headers[header] else { return false }
    return field.split(separator: ",").contains {
      $0.trimmingCharacters(in: .whitespaces).lowercased() == value
    }
  }
}

/// A challenge is neither a transport failure nor a credential failure. It carries only the final
/// response URL and the capturing credential so the caller can hand it to the verification bridge.
public struct ChallengeSignal: Sendable, Equatable {
  public let url: URL
  public let status: Int
  public let authMode: AuthMode
  public let credentialRevision: UInt64?
  public init(url: URL, status: Int, authMode: AuthMode, credentialRevision: UInt64?) {
    self.url = url
    self.status = status
    self.authMode = authMode
    self.credentialRevision = credentialRevision
  }
}

public struct DecodedEnvelope: Sendable {
  public let observation: RequestObservation?
  public let data: JSONValue?
  public let error: ErrorEnvelope
  /// The raw body, for document responses read as text.
  public let body: Data
  public init(
    data: JSONValue?, error: ErrorEnvelope, body: Data = Data(),
    observation: RequestObservation? = nil
  ) {
    self.observation = observation
    self.data = data
    self.error = error
    self.body = body
  }
}

/// Parses transport responses while preserving partial payloads alongside GraphQL `errors`.
/// Callers decide whether required roots are present rather than discarding all data whenever
/// `errors` is non-empty.
public enum ResponseDecoder {
  /// A web document: no JSON is parsed, so the page's text is never mistaken for data or errors.
  public static func document(
    _ response: NetworkResponse, mode: AuthMode, revision: UInt64?
  ) -> DecodedEnvelope {
    DecodedEnvelope(
      data: nil,
      error: ErrorEnvelope(
        transportStatus: response.status, transportFailure: nil, serviceErrors: [],
        decodeIssues: [], authMode: mode, credentialRevision: revision, partialData: false),
      body: response.body, observation: response.observation)
  }

  @concurrent
  public static func decode(
    _ response: NetworkResponse, mode: AuthMode, revision: UInt64?, graphQL: Bool
  ) async throws -> DecodedEnvelope {
    try Task.checkCancellation()
    // A step answered with 204 No Content (a media upload's APPEND) carries no body at all.
    if response.status == 204, response.body.isEmpty {
      return DecodedEnvelope(
        data: nil,
        error: ErrorEnvelope(
          transportStatus: response.status, transportFailure: nil, serviceErrors: [],
          decodeIssues: [], authMode: mode, credentialRevision: revision, partialData: false),
        observation: response.observation)
    }
    let value = try JSONValue.parse(response.body)
    try Task.checkCancellation()
    let data: JSONValue?
    var errors: [ServiceError] = []
    var issues: [DecodeIssue] = []
    if case .object(let object) = value {
      data = graphQL ? object["data"] : value
      if case .array(let rawErrors) = object["errors"] {
        for (index, item) in rawErrors.enumerated() {
          guard case .object(let fields) = item else {
            errors.append(ServiceError(code: nil))
            issues.append(DecodeIssue(path: ["errors"], reason: .malformedError))
            continue
          }
          let code: Int?
          if case .integer(let value) = fields["code"] {
            code = Int(exactly: value)
          } else {
            code = nil
          }
          var path: [ResponsePathComponent] = []
          var pathIsValid = true
          if case .array(let values) = fields["path"] {
            for value in values {
              switch value {
              case .string(let field): path.append(.field(field))
              case .integer(let offset) where offset >= 0: path.append(.index(offset))
              default: pathIsValid = false
              }
            }
          } else if let value = fields["path"], value != .null {
            pathIsValid = false
          }
          if !pathIsValid {
            path = []
            issues.append(
              DecodeIssue(path: ["errors", String(index), "path"], reason: .malformedError))
          }
          errors.append(ServiceError(code: code, path: path, pathIsValid: pathIsValid))
        }
      } else if let malformed = object["errors"], malformed != .null {
        errors.append(ServiceError(code: nil))
        issues.append(DecodeIssue(path: ["errors"], reason: .malformedError))
      }
    } else {
      data = graphQL ? nil : value
    }
    let usable =
      graphQL
      ? data != nil && data != .null
      : data?.objectValue.map { !$0.keys.filter { $0 != "errors" }.isEmpty }
        ?? (data != nil && data != .null)
    return DecodedEnvelope(
      data: data,
      error: ErrorEnvelope(
        transportStatus: response.status, transportFailure: nil,
        serviceErrors: errors, decodeIssues: issues, authMode: mode, credentialRevision: revision,
        partialData: usable && !errors.isEmpty), observation: response.observation)
  }

  public static func transportFailure(_ error: any Error) -> TransportFailure {
    if error is CancellationError { return .cancelled }
    if let transport = error as? TransportError {
      switch transport {
      case .responseTooLarge: return .tooLarge
      default: return .invalidResponse
      }
    }
    if let error = error as? URLError {
      switch error.code {
      case .cancelled: return .cancelled
      case .timedOut: return .timeout
      case .notConnectedToInternet, .networkConnectionLost: return .offline
      case .cannotFindHost, .dnsLookupFailed: return .nameResolution
      case .secureConnectionFailed:
        return FailureCategory.isTLSHandshakeClosed(error) ? .tlsClosed : .tls
      case .serverCertificateHasBadDate, .serverCertificateUntrusted,
        .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
        return .tls
      default: return .connection
      }
    }
    return .connection
  }
}

public enum RedirectError: Error, Sendable {
  case insecure, outsideProfile, writeReplay, tooManyRedirects, invalidLocation
}
public enum RedirectDecision: Sendable {
  case returnResponse
  case follow(URL, crossOrigin: Bool)
}

/// Evaluates HTTP redirects explicitly instead of letting `URLSession` follow them automatically.
/// Enforces two independent boundaries: HTTPS downgrade (or embedded userinfo) is always rejected,
/// and cross-origin hops must stay within `allowedOrigins` and strip credentials before re-signing.
/// A redirect without a `Location` header returns the original response unchanged, and non-GET/HEAD
/// writes are never replayed across redirects.
public struct RedirectPolicy: Sendable {
  public let maximumHops: Int
  public let allowedOrigins: Set<NetworkOrigin>
  public init(maximumHops: Int = 5, allowedOrigins: Set<NetworkOrigin>) {
    self.maximumHops = maximumHops
    self.allowedOrigins = allowedOrigins
  }
  public func evaluate(request: URLRequest, response: NetworkResponse, hops: Int) throws
    -> RedirectDecision
  {
    guard [301, 302, 303, 307, 308].contains(response.status) else { return .returnResponse }
    guard let location = response.headers["location"], !location.isEmpty else {
      return .returnResponse
    }
    guard ["GET", "HEAD"].contains(request.httpMethod ?? "GET") else {
      throw RedirectError.writeReplay
    }
    guard hops < maximumHops else { throw RedirectError.tooManyRedirects }
    guard let url = URL(string: location, relativeTo: response.url)?.absoluteURL,
      var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
    else { throw RedirectError.invalidLocation }
    guard components.scheme?.lowercased() == "https", components.user == nil,
      components.password == nil
    else { throw RedirectError.insecure }
    components.fragment = nil
    guard let target = components.url, let source = request.url else {
      throw RedirectError.invalidLocation
    }
    let origin = try NetworkOrigin(target)
    guard allowedOrigins.contains(origin) else { throw RedirectError.outsideProfile }
    return .follow(target, crossOrigin: origin != (try NetworkOrigin(source)))
  }
  public static func stripCredentials(_ request: URLRequest, target: URL) -> URLRequest {
    var result = request
    result.url = target
    let safe: Set<String> = [
      "accept", "accept-language", "user-agent", "cache-control", "range", "if-none-match",
      "if-modified-since",
    ]
    for name in (request.allHTTPHeaderFields ?? [:]).keys where !safe.contains(name.lowercased()) {
      result.setValue(nil, forHTTPHeaderField: name)
    }
    return result
  }
}
