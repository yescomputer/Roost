public import Foundation
import Synchronization

public enum FileDownloadError: Error, Sendable, Equatable {
  case insecureURL, invalidResponse, tooLarge
  /// Any status but 200, redirects included: a media file is never followed elsewhere.
  case http(Int)
}

public struct DownloadedFile: Sendable, Equatable {
  public let url: URL
  public let byteCount: Int64
  public let contentType: String?
  public init(url: URL, byteCount: Int64, contentType: String?) {
    self.url = url
    self.byteCount = byteCount
    self.contentType = contentType
  }
}

public protocol FileDownloading: Sendable {
  /// Writes the body of a GET for `url` into `destination` as it arrives, never holding the whole
  /// file in memory, and stops once it would exceed `maximumBytes`. A failed or cancelled
  /// download leaves no file behind.
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws
    -> DownloadedFile
}

private final class FileDownloadDelegate: NSObject, URLSessionDataDelegate, Sendable {
  private struct Pending {
    let continuation: CheckedContinuation<DownloadedFile, any Error>
    let destination: URL
    let handle: FileHandle
    let limit: Int64
    var written: Int64 = 0
    var contentType: String?
    var failure: (any Error)?
  }
  private let pending = Mutex<[Int: Pending]>([:])

  func register(
    _ task: URLSessionTask, destination: URL, handle: FileHandle, limit: Int64,
    continuation: CheckedContinuation<DownloadedFile, any Error>
  ) {
    pending.withLock {
      $0[task.taskIdentifier] = Pending(
        continuation: continuation, destination: destination, handle: handle, limit: limit)
    }
  }

  private func fail(_ task: URLSessionTask, _ error: any Error) {
    pending.withLock { $0[task.taskIdentifier]?.failure = error }
    task.cancel()
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse else {
      fail(dataTask, FileDownloadError.invalidResponse)
      completionHandler(.cancel)
      return
    }
    guard http.statusCode == 200 else {
      fail(dataTask, FileDownloadError.http(http.statusCode))
      completionHandler(.cancel)
      return
    }
    let tooLarge = pending.withLock { state -> Bool in
      guard var entry = state[dataTask.taskIdentifier] else { return false }
      entry.contentType = http.value(forHTTPHeaderField: "Content-Type")
      state[dataTask.taskIdentifier] = entry
      return http.expectedContentLength > entry.limit
    }
    if tooLarge {
      fail(dataTask, FileDownloadError.tooLarge)
      completionHandler(.cancel)
      return
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let failure = pending.withLock { state -> (any Error)? in
      guard var entry = state[dataTask.taskIdentifier], entry.failure == nil else { return nil }
      guard Int64(data.count) <= entry.limit - entry.written else {
        return FileDownloadError.tooLarge
      }
      do {
        try entry.handle.write(contentsOf: data)
      } catch {
        return error
      }
      entry.written += Int64(data.count)
      state[dataTask.taskIdentifier] = entry
      return nil
    }
    if let failure { fail(dataTask, failure) }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    guard let entry = pending.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else {
      return
    }
    try? entry.handle.close()
    if let failure = entry.failure ?? error {
      try? FileManager.default.removeItem(at: entry.destination)
      entry.continuation.resume(throwing: failure)
      return
    }
    entry.continuation.resume(
      returning: DownloadedFile(
        url: entry.destination, byteCount: entry.written, contentType: entry.contentType))
  }

  // Redirects end the download as their own status instead of being followed.
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

/// Downloads public media files over an ephemeral session that stores no Cookies, credentials or
/// cache and sends none: saving a post's media never carries the account.
public final class URLSessionFileDownloader: FileDownloading {
  private let session: URLSession
  private let delegate: FileDownloadDelegate

  public init(configuration: URLSessionConfiguration = .ephemeral) throws(TransportError) {
    guard let configuration = configuration.copy() as? URLSessionConfiguration else {
      throw .invalidConfiguration
    }
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.waitsForConnectivity = false
    configuration.httpAdditionalHeaders = nil
    delegate = FileDownloadDelegate()
    session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }

  deinit { session.invalidateAndCancel() }

  public func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws
    -> DownloadedFile
  {
    guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
      url.host?.isEmpty == false
    else { throw FileDownloadError.insecureURL }
    guard maximumBytes > 0 else { throw TransportError.invalidConfiguration }
    try Task.checkCancellation()
    guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown)
    }
    let handle: FileHandle
    do { handle = try FileHandle(forWritingTo: destination) } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
    let slot = CancellationSlot()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        let task = session.dataTask(with: request)
        delegate.register(
          task, destination: destination, handle: handle, limit: maximumBytes,
          continuation: continuation)
        slot.install(task)
        task.resume()
      }
    } onCancel: {
      slot.cancel()
    }
  }
}
