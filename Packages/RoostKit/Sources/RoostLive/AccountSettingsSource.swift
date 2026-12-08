public import Foundation
import RoostContracts
import RoostIdentity
public import RoostNetworking
import RoostPlatform

public enum AccountSettingsError: Error, Sendable, Equatable { case unconfigured }

/// A reviewed GET description of a REST settings endpoint (`X-REST-01`), carrying its fixed query
/// items, headers, bearer mode, and transaction-ID requirement.
public struct SettingsRequestProfile: Sendable {
  public let read: PipelineEndpoint
  public let readQuery: [URLQueryItem]
  public let bearer: TimelineBearer
  public let transactionIDs: Bool

  public init(
    read: PipelineEndpoint, readQuery: [URLQueryItem],
    bearer: TimelineBearer, transactionIDs: Bool = false
  ) {
    self.read = read
    self.readQuery = readQuery
    self.bearer = bearer
    self.transactionIDs = transactionIDs
  }

  /// A read profile built only from the record: its key, digest, URL, query items, fixed
  /// headers and whether it needs transaction IDs.
  static func reviewed(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> SettingsRequestProfile?
  {
    guard let record, record.response == .json, record.operationID == nil,
      record.method == "GET", record.encoding == .getJSON, let url = record.baseURL
    else { return nil }
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: .read, idempotent: true, graphQL: false, requiredRoots: Set(record.requiredRoots),
      maximumBytes: 1024 * 1024,
      timeout: TimeoutProfile(name: "web-rest-read", idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: record.headers),
      redirects: RedirectPolicy(maximumHops: 2, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 2),
      challenge: .cloudflare)
    return SettingsRequestProfile(
      read: endpoint, readQuery: record.queryItems,
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required)
  }
}
