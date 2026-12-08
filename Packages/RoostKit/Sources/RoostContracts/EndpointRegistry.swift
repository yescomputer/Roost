public import RoostIdentity

public enum Channel: String, Hashable, Sendable, Codable {
  case web, native, external
}

public enum RequestEncoding: String, Hashable, Sendable, Codable {
  case getJSON, postObject, postJSONString, form, multipart, stream
  /// A plain GET of a web document, without query parameters or body.
  case document
  /// A POST whose body is a JSON object sent as text (`text/plain`), as X's translation is.
  case postText
  /// X-MEDIA-01's steps on one address: the parameters in the query, and for APPEND a
  /// multipart body carrying the segment.
  case mediaUpload
}

public struct EndpointKey: Hashable, Sendable, Codable {
  public let contractID: String
  public let channel: Channel
  public let operationID: String?
  public let path: String?
  public let encoding: RequestEncoding
  public let profileVersion: Int

  public init(
    contractID: String, channel: Channel, operationID: String?, path: String?,
    encoding: RequestEncoding, profileVersion: Int
  ) {
    self.contractID = contractID
    self.channel = channel
    self.operationID = operationID
    self.path = path
    self.encoding = encoding
    self.profileVersion = profileVersion
  }
}

public enum ContractError: TimelineUnavailableError, Sendable { case unavailable }

public struct EndpointRegistry: Sendable {
  public static let bundled = EndpointRegistry()
  private let reviewedByID: [String: ReviewedEndpoint]
  private let reviewedByKey: [EndpointKey: ReviewedEndpoint]

  private init() {
    reviewedByID = Dictionary(
      uniqueKeysWithValues: GeneratedEndpoints.reviewed.map { ($0.id, $0) })
    reviewedByKey = Dictionary(
      uniqueKeysWithValues: GeneratedEndpoints.reviewed.map { ($0.key, $0) })
  }

  /// Every enabled reviewed request description.
  public var reviewed: [ReviewedEndpoint] { reviewedByID.values.sorted { $0.id < $1.id } }

  func reviewed(id: String) -> ReviewedEndpoint? { reviewedByID[id] }

  public func reviewed(_ id: EndpointID) -> ReviewedEndpoint? { reviewedByID[id.rawValue] }

  public func reviewed(_ id: PlannedEndpointID) -> ReviewedEndpoint? { reviewedByID[id.rawValue] }

  public func require(_ id: EndpointID) throws(ContractError) -> ReviewedEndpoint {
    guard let record = reviewedByID[id.rawValue] else { throw .unavailable }
    return record
  }

  /// Only a reviewed record whose key matches exactly may run. Snapshot contracts without an
  /// enabled reviewed record never run.
  public func require(_ key: EndpointKey) throws(ContractError) -> ReviewedEndpoint {
    guard let record = reviewedByKey[key] else {
      throw .unavailable
    }
    return record
  }
}
