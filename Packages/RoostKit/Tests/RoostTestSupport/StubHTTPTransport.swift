public import Foundation
public import RoostNetworking

/// Reusable deterministic HTTP transport test double for scripted responses, upload capture,
/// and dynamic per-request handlers across test targets.
public actor StubHTTPTransport: HTTPTransport {
  public typealias Handler = @Sendable (URLRequest, Int) async throws -> NetworkResponse

  private var scripted: [Result<NetworkResponse, any Error>]
  private var handler: Handler?

  public private(set) var sent: [URLRequest] = []
  public private(set) var uploadedFiles: [URL] = []

  public init(responses: [NetworkResponse] = []) {
    scripted = responses.map { .success($0) }
  }

  public init(_ responses: [NetworkResponse]) {
    scripted = responses.map { .success($0) }
  }

  public init(results: [Result<NetworkResponse, any Error>]) {
    scripted = results
  }

  public init(routing responses: [NetworkResponse]) {
    scripted = responses.map { .success($0) }
  }

  public init(handler: @escaping Handler) {
    scripted = []
    self.handler = handler
  }

  public func append(_ response: NetworkResponse) {
    scripted.append(.success(response))
  }

  public func append(error: any Error) {
    scripted.append(.failure(error))
  }

  public func setHandler(_ handler: Handler?) {
    self.handler = handler
  }

  public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    sent.append(request)
    if let handler {
      return try await handler(request, maximumBytes)
    }
    guard !scripted.isEmpty else { throw URLError(.cannotConnectToHost) }
    // Reads sent together reach the transport in either order, so each request takes the
    // first scripted response for its own path; one for another path is used only when none
    // match.
    if let path = request.url?.path,
      let index = scripted.firstIndex(where: { (try? $0.get())?.url.path == path })
    {
      return try scripted.remove(at: index).get()
    }
    return try scripted.removeFirst().get()
  }

  public func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> NetworkResponse {
    guard request.httpBody == nil else { throw TransportError.invalidConfiguration }
    uploadedFiles.append(file)
    var captured = request
    captured.httpBody = try Data(contentsOf: file)
    progress?(Int64(captured.httpBody?.count ?? 0))
    return try await send(captured, maximumBytes: maximumBytes)
  }
}
