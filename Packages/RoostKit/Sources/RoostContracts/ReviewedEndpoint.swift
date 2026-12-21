public import Foundation
public import RoostIdentity

/// How a reviewed endpoint's response body is read.
public enum ReviewedResponse: String, Sendable, Codable {
  /// A JSON body; GraphQL responses carry `data` / `errors`.
  case json
  /// A web document read as text (for example the home page, X-WEB-03).
  case document
  /// One JSON object per line, handed to the decoder as text (X's streamed translation,
  /// X-REST-32); there are no roots or GraphQL errors to check.
  case jsonLines
  /// A write confirmed by an empty response. Nonempty bodies are still decoded as JSON so
  /// service errors retain their normal authentication and rate-limit handling.
  case empty
}

/// Where a reviewed request's `Authorization` comes from.
public enum ReviewedBearer: String, Sendable, Codable {
  /// No `Authorization` header.
  case none
  /// The public web client token, read at runtime from the web client's own script. It never
  /// ships in the app or the repository.
  case webClient
}

/// Whether a reviewed request carries `x-client-transaction-id`.
public enum ReviewedTransactionID: String, Sendable, Codable {
  /// Observed working without the header (see the channel probe report).
  case omitted
  /// Must carry the header; without a verified generator the request is not sent.
  case required
}

public enum ReviewedEndpointError: Error, Sendable, Equatable {
  case invalidTemplate, undeclaredVariable, disallowedValue
}

/// A request description reviewed against a recorded observation of X's own client, bound to
/// a contract in the snapshot. The snapshot keeps its `not_run` status; the review adds only
/// what the observation proved: the current operation ID, host and path, encoding, static
/// variables, features and field toggles, fixed headers and the response root. Which runtime
/// variables a caller may add is declared too, so a caller cannot send an unreviewed field.
///
/// Only records `Contracts/enabled.json` enables with fixtures are generated into the app.
public struct ReviewedEndpoint: Sendable, Equatable, Identifiable {
  public let id: String
  public let contractID: String
  public let operationName: String
  public let channel: Channel
  public let profileVersion: Int
  public let operationID: String?
  public let method: String
  public let url: String
  public let encoding: RequestEncoding
  public let response: ReviewedResponse
  public let bearer: ReviewedBearer
  public let transactionID: ReviewedTransactionID
  /// Fixed request headers from the observation, besides the browser profile and credentials.
  public let headers: [String: String]
  /// Variables a caller may add per request (for example a cursor or the focal post).
  public let requestVariables: [String]
  /// The only values a request variable may take, where the observation showed a closed set.
  public let requestValues: [String: [String]]
  /// Extra body fields the observed client sent (`queryId`: the operation ID).
  public let bodyFields: [String]
  /// Fixed query items the observed client sent on a REST read; GraphQL and documents have none.
  public let query: [String: String]
  public let requiredRoots: [String]
  /// Where the timeline or result lives under the response's `data`, when it has one.
  public let resultPath: [String]?
  /// SHA-256 of the canonical review record; bound into every request fingerprint.
  public let digest: String
  let variablesJSON: String?
  let featuresJSON: String?
  let fieldTogglesJSON: String?
  /// The static JSON above, parsed once when the registry is built rather than per request.
  private let staticVariables: [String: JSONValue]?
  public let features: [String: JSONValue]?
  public let fieldToggles: [String: JSONValue]?
  public let key: EndpointKey
  public let baseURL: URL?

  init(
    id: String, contractID: String, operationName: String, channel: Channel, profileVersion: Int,
    operationID: String?, method: String, url: String, encoding: RequestEncoding,
    response: ReviewedResponse, bearer: ReviewedBearer, transactionID: ReviewedTransactionID,
    headers: [String: String], requestVariables: [String], requestValues: [String: [String]],
    bodyFields: [String], query: [String: String], requiredRoots: [String],
    resultPath: [String]?, digest: String,
    variablesJSON: String?, featuresJSON: String?, fieldTogglesJSON: String?
  ) {
    self.id = id
    self.contractID = contractID
    self.operationName = operationName
    self.channel = channel
    self.profileVersion = profileVersion
    self.operationID = operationID
    self.method = method
    self.url = url
    self.encoding = encoding
    self.response = response
    self.bearer = bearer
    self.transactionID = transactionID
    self.headers = headers
    self.requestVariables = requestVariables
    self.requestValues = requestValues
    self.bodyFields = bodyFields
    self.query = query
    self.requiredRoots = requiredRoots
    self.resultPath = resultPath
    self.digest = digest
    self.variablesJSON = variablesJSON
    self.featuresJSON = featuresJSON
    self.fieldTogglesJSON = fieldTogglesJSON
    staticVariables = Self.object(variablesJSON ?? "{}")
    features = Self.object(featuresJSON)
    fieldToggles = Self.object(fieldTogglesJSON)
    let baseURL = URL(string: url)
    self.baseURL = baseURL
    key = EndpointKey(
      contractID: contractID, channel: channel, operationID: operationID,
      path: baseURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
        .percentEncodedPath, encoding: encoding, profileVersion: profileVersion)
  }

  /// The reviewed SearchSafety route has a variable path. Its single viewer segment
  /// is supplied by the account service, never by search input or a page target.
  public func viewerURL(_ userID: String) throws -> URL {
    guard ["SearchSafetyReadonly", "SearchSafety"].contains(operationName),
      !userID.isEmpty, userID.utf8.count <= 1024,
      userID.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0)
          || (97...122).contains($0) || $0 == 45 || $0 == 95
      }),
      let result = URL(string: url.replacingOccurrences(of: "{viewer}", with: userID))
    else { throw ReviewedEndpointError.invalidTemplate }
    return result
  }

  package func translationURL(post: String, language: String) throws -> URL {
    guard operationName == "TranslateTweet",
      (1...20).contains(post.utf8.count), post.utf8.allSatisfy({ (48...57).contains($0) }),
      language.wholeMatch(of: /[a-z]{2,3}(-[a-z]{2,4})?/) != nil,
      let result = URL(
        string: url.replacingOccurrences(of: "{post}", with: post)
          .replacingOccurrences(of: "{language}", with: language))
    else { throw ReviewedEndpointError.invalidTemplate }
    return result
  }

  public func matchesRuntimeURL(_ value: URL) -> Bool {
    if operationName == "TranslateTweet" {
      guard
        let match = value.path.firstMatch(
          of: /tweetId=([0-9]+),destinationLanguage=Some\(([a-z-]+)\)/)
      else { return false }
      return (try? translationURL(post: String(match.1), language: String(match.2))) == value
    }
    if value == baseURL { return !url.contains("{viewer}") }
    guard ["SearchSafetyReadonly", "SearchSafety"].contains(operationName),
      let parts = URLComponents(url: value, resolvingAgainstBaseURL: false),
      parts.query == nil, parts.fragment == nil,
      value.pathComponents.count == 10
    else { return false }
    let viewer = value.pathComponents[7]
    return (try? viewerURL(viewer)) == value
  }

  /// The reviewed query items in a stable order, for a REST read's URL.
  public var queryItems: [URLQueryItem] {
    query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
  }

  /// The reviewed static variables plus the caller's values. Only declared request variables
  /// are accepted; a missing value leaves the key out rather than sending a default.
  public func variables(adding values: [String: JSONValue] = [:]) throws(ReviewedEndpointError)
    -> [String: JSONValue]
  {
    guard var object = staticVariables else { throw .invalidTemplate }
    for (key, value) in values {
      guard requestVariables.contains(key) else { throw .undeclaredVariable }
      if let allowed = requestValues[key] {
        guard let text = value.stringValue, allowed.contains(text) else { throw .disallowedValue }
      }
      object[key] = value
    }
    try UnsentRequestValidation.validate(operation: operationName, values: object)
    try NotificationRequestValidation.validate(
      operation: operationName, method: method, values: object)
    try ExploreRequestValidation.validate(operation: operationName, values: object)
    return object
  }

  private static func object(_ text: String?) -> [String: JSONValue]? {
    guard let text,
      case .object(let object)? = try? JSONValue.parse(Data(text.utf8))
    else { return nil }
    return object
  }
}
