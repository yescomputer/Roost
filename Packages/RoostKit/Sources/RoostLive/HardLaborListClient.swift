public import Foundation
public import RoostDomain
public import RoostNetworking
import RoostPlatform

/// Fetches hardlabor.ai's public listed-accounts JSON without any X credentials or redirects.
public struct HardLaborListClient: HardLaborListFetching {
  public static let maximumBytes = 2 * 1024 * 1024
  private let transport: any HTTPTransport
  private let endpoint: URL

  public init(
    transport: any HTTPTransport,
    endpoint: URL = HardLaborFilterList.endpoint
  ) {
    self.transport = transport
    self.endpoint = endpoint
  }

  public func fetchListed(now: Date = Date()) async -> Result<
    HardLaborListedSnapshot, HardLaborFetchFailure
  > {
    await Self.fetch(endpoint: endpoint, transport: transport, now: now)
  }

  private struct ResponsePayload: Decodable {
    let handles: [String]
  }

  @concurrent
  private static func fetch(
    endpoint: URL, transport: any HTTPTransport, now: Date
  ) async -> Result<HardLaborListedSnapshot, HardLaborFetchFailure> {
    guard endpoint.scheme?.lowercased() == "https", endpoint.host?.isEmpty == false else {
      return .failure(.unexpectedResponse)
    }
    var request = URLRequest(url: endpoint)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let response: NetworkResponse
    do {
      response = try await transport.send(
        request, maximumBytes: maximumBytes, priority: .background)
    } catch is CancellationError {
      return .failure(.cancelled)
    } catch TransportError.responseTooLarge {
      return .failure(.tooLarge)
    } catch let error as URLError where error.code == .cancelled {
      return .failure(.cancelled)
    } catch {
      return .failure(.network)
    }
    switch response.status {
    case 200 where response.url == endpoint:
      break
    case 429:
      return .failure(.rateLimited)
    default:
      return .failure(.unexpectedResponse)
    }
    guard let decoded = try? JSONDecoder().decode(ResponsePayload.self, from: response.body) else {
      return .failure(.unexpectedResponse)
    }
    let snapshot = HardLaborListedSnapshot(handles: decoded.handles, fetchedAt: now)
    guard !snapshot.handles.isEmpty else { return .failure(.empty) }
    return .success(snapshot)
  }
}
