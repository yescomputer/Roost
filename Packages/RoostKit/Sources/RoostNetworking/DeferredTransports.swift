public import Foundation

/// Owns no session until the first operation. Construction is synchronous within this actor,
/// so concurrent operations share one backend; only the backend operation can suspend.
/// Configuration errors propagate before forwarding, without replay or fallback.
public actor DeferredHTTPTransport: HTTPTransport {
  private let make: @Sendable () throws -> any HTTPTransport
  private var backend: (any HTTPTransport)?

  public init(make: @escaping @Sendable () throws -> any HTTPTransport) { self.make = make }

  private func resolve() throws -> any HTTPTransport {
    try Task.checkCancellation()
    let resolved: any HTTPTransport
    if let backend {
      resolved = backend
    } else {
      let created = try make()
      backend = created
      resolved = created
    }
    try Self.validateResolvedBackend(resolved)
    return resolved
  }

  public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await resolve().send(request, maximumBytes: maximumBytes)
  }

  public func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    try await resolve().send(request, maximumBytes: maximumBytes, priority: priority)
  }

  public func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws
    -> NetworkResponse
  {
    try await resolve().upload(
      request, fromFile: file, maximumBytes: maximumBytes, progress: progress)
  }
}

#if DEBUG
  extension DeferredHTTPTransport: DebugTransportDispatchReporting {
    static func validateResolvedBackend(_ resolved: any HTTPTransport) throws {
      if DebugTransportDispatch.onTransportDispatch != nil,
        !(resolved is any DebugTransportDispatchReporting)
      {
        throw TransportError.invalidConfiguration
      }
    }
  }
#else
  extension DeferredHTTPTransport {
    static func validateResolvedBackend(_ resolved: any HTTPTransport) throws {}
  }
#endif

/// Creating a media saver or installing it in a view's environment does not create the
/// downloader's session. One actual download resolves it, preserving the original file limit,
/// response validation and cancellation behavior.
public actor DeferredFileDownloader: FileDownloading {
  private let make: @Sendable () throws -> any FileDownloading
  private var backend: (any FileDownloading)?

  public init(make: @escaping @Sendable () throws -> any FileDownloading) { self.make = make }

  private func resolve() throws -> any FileDownloading {
    try Task.checkCancellation()
    if let backend { return backend }
    let created = try make()
    backend = created
    return created
  }

  public func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws
    -> DownloadedFile
  {
    try await resolve().download(url, to: destination, maximumBytes: maximumBytes)
  }
}
