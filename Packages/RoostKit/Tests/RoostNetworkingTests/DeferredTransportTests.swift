import Foundation
import RoostNetworking
import Synchronization
import Testing

private final class DeferredFactoryCounter: Sendable {
  private let count = Mutex(0)
  func next() -> Int {
    count.withLock {
      $0 += 1
      return $0
    }
  }
  var value: Int { count.withLock { $0 } }
}

private actor DeferredRecordingTransport: HTTPTransport {
  struct Call: Sendable {
    let request: URLRequest
    let limit: Int
    let priority: NetworkPriority?
    let file: URL?
  }
  private(set) var calls: [Call] = []
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    calls.append(Call(request: request, limit: maximumBytes, priority: nil, file: nil))
    return NetworkResponse(url: try #require(request.url), status: 200)
  }
  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) throws
    -> NetworkResponse
  {
    calls.append(Call(request: request, limit: maximumBytes, priority: priority, file: nil))
    return NetworkResponse(url: try #require(request.url), status: 200)
  }
  func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) throws
    -> NetworkResponse
  {
    calls.append(Call(request: request, limit: maximumBytes, priority: nil, file: file))
    progress?(7)
    return NetworkResponse(url: try #require(request.url), status: 204)
  }
}

private actor DeferredRecordingDownloader: FileDownloading {
  struct Call: Sendable, Equatable {
    let source: URL
    let destination: URL
    let limit: Int64
  }
  private(set) var calls: [Call] = []
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) throws -> DownloadedFile {
    calls.append(Call(source: url, destination: destination, limit: maximumBytes))
    return DownloadedFile(url: destination, byteCount: 1, contentType: "image/png")
  }
}

struct DeferredTransportTests {
  private enum FactoryFailure: Error { case expected }

  @Test func concurrentHTTPUseConstructsOnceAndPreservesPriorityUploadAndLimits() async throws {
    let created = DeferredFactoryCounter()
    let backend = DeferredRecordingTransport()
    let deferred = DeferredHTTPTransport {
      _ = created.next()
      return backend
    }
    #expect(created.value == 0)
    let request = URLRequest(url: try #require(URL(string: "https://fixture.invalid/example")))
    try await withThrowingTaskGroup(of: Void.self) { group in
      for limit in 1...8 {
        group.addTask {
          _ = try await deferred.send(request, maximumBytes: limit, priority: .interactive)
        }
      }
      try await group.waitForAll()
    }
    _ = try await deferred.send(request, maximumBytes: 9)
    let file = URL(fileURLWithPath: "/synthetic-upload")
    let bytes = Mutex<[Int64]>([])
    #expect(
      try await deferred.upload(
        request, fromFile: file, maximumBytes: 10,
        progress: { value in bytes.withLock { $0.append(value) } }
      ).status == 204)
    #expect(bytes.withLock { $0 } == [7])
    #expect(created.value == 1)
    let calls = await backend.calls
    try #require(calls.count == 10)
    #expect(Set(calls.prefix(8).map(\.limit)) == Set(1...8))
    #expect(calls.prefix(8).allSatisfy { $0.priority == .interactive })
    #expect(calls.allSatisfy { $0.request == request })
    #expect(calls[8].limit == 9 && calls[8].priority == nil)
    #expect(calls[9].limit == 10 && calls[9].file == file)
  }

  @Test func concurrentDownloadsConstructOnceAndPreserveDestinationsAndBudgets() async throws {
    let created = DeferredFactoryCounter()
    let backend = DeferredRecordingDownloader()
    let deferred = DeferredFileDownloader {
      _ = created.next()
      return backend
    }
    #expect(created.value == 0)
    let source = try #require(URL(string: "https://fixture.invalid/photo"))
    try await withThrowingTaskGroup(of: Void.self) { group in
      for index in 1...8 {
        group.addTask {
          let destination = URL(fileURLWithPath: "/synthetic-download-\(index)")
          let result = try await deferred.download(
            source, to: destination, maximumBytes: Int64(index))
          #expect(result.url == destination && result.byteCount == 1)
        }
      }
      try await group.waitForAll()
    }
    #expect(created.value == 1)
    let calls = await backend.calls
    #expect(calls.count == 8)
    #expect(Set(calls.map(\.limit)) == Set((1...8).map(Int64.init)))
    #expect(
      calls.allSatisfy {
        $0.source == source && $0.destination.path == "/synthetic-download-\($0.limit)"
      })
  }

  @Test func failedConstructionDoesNotForwardOrReplayTheOperation() async throws {
    let created = DeferredFactoryCounter()
    let backend = DeferredRecordingTransport()
    let deferred = DeferredHTTPTransport {
      if created.next() == 1 { throw FactoryFailure.expected }
      return backend
    }
    let request = URLRequest(url: try #require(URL(string: "https://fixture.invalid/write")))
    let file = URL(fileURLWithPath: "/synthetic-upload")
    await #expect(throws: FactoryFailure.expected) {
      try await deferred.upload(request, fromFile: file, maximumBytes: 3)
    }
    #expect(await backend.calls.isEmpty)
    #expect(created.value == 1)
    _ = try await deferred.send(request, maximumBytes: 4)
    #expect(created.value == 2)
    let calls = await backend.calls
    try #require(calls.count == 1)
    #expect(calls[0].file == nil && calls[0].limit == 4)
  }
}
