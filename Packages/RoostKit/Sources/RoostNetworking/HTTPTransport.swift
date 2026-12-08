public import Foundation
public import RoostIdentity
import Synchronization

public enum TransportError: Error, Sendable {
  case invalidConfiguration, insecureURL, invalidResponse, responseTooLarge, fileUploadUnavailable
}

public struct NetworkTiming: Sendable {
  public let dnsSeconds: TimeInterval?
  public let connectSeconds: TimeInterval?
  public let tlsSeconds: TimeInterval?
  public let protocolName: String?
}

public struct NetworkResponse: Sendable {
  public let url: URL
  public let status: Int
  public let headers: [String: String]
  public let body: Data
  public let timings: [NetworkTiming]
  public let requestStartedAt: Date?
  public let responseReceivedAt: Date?
  /// The underlying HTTP attempt's order, shared by every coalesced consumer.
  public let observation: RequestObservation?
  #if DEBUG
    /// Opaque local probe ownership; never encoded, logged or sent in a request.
    public var debugLiveRunPermit: UUID?

    private func applyingMetadata(to response: Self) -> Self {
      var copy = response
      copy.debugLiveRunPermit = debugLiveRunPermit
      return copy
    }
  #else
    private func applyingMetadata(to response: Self) -> Self { response }
  #endif

  public init(
    url: URL, status: Int, headers: [String: String] = [:], body: Data = Data(),
    timings: [NetworkTiming] = [], requestStartedAt: Date? = nil, responseReceivedAt: Date? = nil,
    observation: RequestObservation? = nil
  ) {
    self.url = url
    self.status = status
    self.body = body
    self.timings = timings
    self.requestStartedAt = requestStartedAt
    self.responseReceivedAt = responseReceivedAt
    self.observation = observation
    self.headers = headers.reduce(into: [:]) { $0[$1.key.lowercased()] = $1.value }
  }

  func observed(_ observation: RequestObservation?) -> Self {
    applyingMetadata(
      to: Self(
        url: url, status: status, headers: headers, body: body, timings: timings,
        requestStartedAt: requestStartedAt, responseReceivedAt: responseReceivedAt,
        observation: observation))
  }

  /// Status, body size, protocol and connection setup milliseconds, for signposts.
  public var timingSummary: String {
    let setup = timings.compactMap(\.connectSeconds).reduce(0, +)
    return "\(status) \(body.count) \(timings.last?.protocolName ?? "-") \(Int(setup * 1000))"
  }
}

public enum NetworkPriority: Sendable, Hashable { case background, normal, interactive }

public protocol HTTPTransport: Sendable {
  /// A caller-owned, stable file for one write. No fallback reads the whole file into memory.
  func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)?
  ) async throws
    -> NetworkResponse
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse
  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
}
extension HTTPTransport {
  public func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws
    -> NetworkResponse
  {
    throw TransportError.fileUploadUnavailable
  }
  public func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    try await send(request, maximumBytes: maximumBytes)
  }
}

final class CancellationSlot: Sendable {
  private struct State {
    var task: URLSessionTask?
    var cancelled = false
  }
  private let state = Mutex(State())
  func install(_ task: URLSessionTask) {
    let cancelled = state.withLock {
      $0.task = task
      return $0.cancelled
    }
    if cancelled { task.cancel() }
  }
  func cancel() {
    let task = state.withLock {
      $0.cancelled = true
      return $0.task
    }
    task?.cancel()
  }
}

private final class TransportDelegate: NSObject, URLSessionDataDelegate, Sendable {
  private struct Pending {
    let continuation: CheckedContinuation<NetworkResponse, any Error>
    let maximumBytes: Int
    let progress: (@Sendable (Int64) -> Void)?
    let maximumSentBytes: Int64
    var sentBytes: Int64 = 0
    let startedAt = Date()
    var response: HTTPURLResponse?
    var body = Data()
    var timings: [NetworkTiming] = []
  }
  private let pending = Mutex<[Int: Pending]>([:])

  func register(
    _ task: URLSessionTask, limit: Int,
    progress: (@Sendable (Int64) -> Void)? = nil, maximumSentBytes: Int64 = 0,
    continuation: CheckedContinuation<NetworkResponse, any Error>
  ) {
    pending.withLock {
      $0[task.taskIdentifier] = Pending(
        continuation: continuation, maximumBytes: limit, progress: progress,
        maximumSentBytes: maximumSentBytes)
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64, totalBytesExpectedToSend: Int64
  ) {
    guard task.state == .running else { return }
    let delivery = pending.withLock { state -> ((@Sendable (Int64) -> Void), Int64)? in
      let id = task.taskIdentifier
      guard let entry = state[id], let progress = entry.progress else { return nil }
      let sent = min(entry.maximumSentBytes, max(0, totalBytesSent))
      guard sent > entry.sentBytes else { return nil }
      state[id]?.sentBytes = sent
      return (progress, sent)
    }
    // Callers can reenter transport code; never invoke their callback while holding the lock.
    if let (progress, sent) = delivery { progress(sent) }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse else {
      let entry = pending.withLock { $0.removeValue(forKey: dataTask.taskIdentifier) }
      completionHandler(.cancel)
      entry?.continuation.resume(throwing: TransportError.invalidResponse)
      return
    }
    let allowed = pending.withLock { state in
      guard var entry = state[dataTask.taskIdentifier] else { return false }
      entry.response = http
      state[dataTask.taskIdentifier] = entry
      return true
    }
    completionHandler(allowed ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let failed = pending.withLock { state -> CheckedContinuation<NetworkResponse, any Error>? in
      let id = dataTask.taskIdentifier
      guard let remaining = state[id].map({ $0.maximumBytes - $0.body.count }) else { return nil }
      guard data.count <= remaining else {
        return state.removeValue(forKey: id)?.continuation
      }
      // Dictionary's modifying accessor lends the stored buffer directly. Taking a Pending
      // copy first would retain that buffer and make every append copy all preceding chunks.
      state[id]?.body.append(data)
      return nil
    }
    if let failed {
      dataTask.cancel()
      failed.resume(throwing: TransportError.responseTooLarge)
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    guard let entry = pending.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else {
      return
    }
    if let error {
      entry.continuation.resume(throwing: error)
      return
    }
    guard let response = entry.response, let url = response.url else {
      entry.continuation.resume(throwing: TransportError.invalidResponse)
      return
    }
    let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, pair in
      if let name = pair.key as? String, let value = pair.value as? String { result[name] = value }
    }
    entry.continuation.resume(
      returning: NetworkResponse(
        url: url, status: response.statusCode, headers: headers, body: entry.body,
        timings: entry.timings, requestStartedAt: entry.startedAt, responseReceivedAt: Date()))
  }

  // All redirects return to the policy layer, including writes. URLSession never replays them.
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    completionHandler(.performDefaultHandling, nil)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    func elapsed(_ first: Date?, _ last: Date?) -> TimeInterval? {
      guard let first, let last else { return nil }
      return max(0, last.timeIntervalSince(first))
    }
    let timings = metrics.transactionMetrics.map {
      NetworkTiming(
        dnsSeconds: elapsed($0.domainLookupStartDate, $0.domainLookupEndDate),
        connectSeconds: elapsed($0.connectStartDate, $0.connectEndDate),
        tlsSeconds: elapsed($0.secureConnectionStartDate, $0.secureConnectionEndDate),
        protocolName: $0.networkProtocolName)
    }
    pending.withLock { $0[task.taskIdentifier]?.timings = timings }
  }
}

/// Ephemeral HTTPS-only `URLSession` transport with cookies, credential storage and caches
/// disabled so every credential decision passes through `RequestAuthenticator` and every redirect
/// returns to `RedirectPolicy`. Uses system TLS trust evaluation without custom `SecTrust`
/// overrides or certificate pinning, and relies on system DNS resolution.
public final class URLSessionTransport: HTTPTransport {
  private let session: URLSession
  private let delegate: TransportDelegate

  public init(configuration: URLSessionConfiguration = .ephemeral) throws(TransportError) {
    guard let configuration = configuration.copy() as? URLSessionConfiguration else {
      throw .invalidConfiguration
    }
    // Background sessions always follow redirects and do not call the redirect delegate.
    // They cannot satisfy this transport's credential boundary or no-write-replay contract.
    guard configuration.identifier == nil else { throw .invalidConfiguration }
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.waitsForConnectivity = false
    configuration.httpAdditionalHeaders = nil
    delegate = TransportDelegate()
    session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }

  deinit { session.invalidateAndCancel() }

  public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }

  public func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    guard let url = request.url, url.scheme?.lowercased() == "https", url.user == nil,
      url.password == nil
    else { throw TransportError.insecureURL }
    guard maximumBytes > 0 else { throw TransportError.invalidConfiguration }
    try Task.checkCancellation()
    let slot = CancellationSlot()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let task = session.dataTask(with: request)
        switch priority {
        case .background: task.priority = URLSessionTask.lowPriority
        case .normal: task.priority = URLSessionTask.defaultPriority
        case .interactive: task.priority = URLSessionTask.highPriority
        }
        delegate.register(task, limit: maximumBytes, continuation: continuation)
        slot.install(task)
        task.resume()
        Self.notifyTaskResumed()
      }
    } onCancel: {
      slot.cancel()
    }
  }
  /// File-backed transfer under the same redirect, TLS, response-size and cancellation policy.
  /// This is a default/ephemeral upload, not a daemon-backed background session.
  public func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws
    -> NetworkResponse
  {
    guard let url = request.url, url.scheme?.lowercased() == "https", url.user == nil,
      url.password == nil
    else { throw TransportError.insecureURL }
    guard maximumBytes > 0, file.isFileURL, request.httpBody == nil,
      request.httpBodyStream == nil, ["POST", "PUT"].contains(request.httpMethod ?? "")
    else { throw TransportError.invalidConfiguration }
    let values = try file.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
      let count = values.fileSize, count > 0,
      request.value(forHTTPHeaderField: "Content-Length").map({ $0 == String(count) }) ?? true
    else { throw TransportError.invalidConfiguration }
    try Task.checkCancellation()
    let slot = CancellationSlot()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let task = session.uploadTask(with: request, fromFile: file)
        delegate.register(
          task, limit: maximumBytes, progress: progress, maximumSentBytes: Int64(count),
          continuation: continuation)
        slot.install(task)
        task.resume()
        Self.notifyTaskResumed()
      }
    } onCancel: {
      slot.cancel()
    }
  }

}

#if DEBUG
  extension URLSessionTransport: DebugTransportDispatchReporting {
    static func notifyTaskResumed() {
      DebugTransportDispatch.onTransportDispatch?()
    }
  }
#else
  extension URLSessionTransport {
    static func notifyTaskResumed() {}
  }
#endif
