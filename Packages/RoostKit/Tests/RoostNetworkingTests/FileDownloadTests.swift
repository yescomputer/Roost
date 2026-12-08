import Foundation
import Synchronization
import Testing

@testable import RoostNetworking

private struct StubResponse: Sendable {
  var status = 200
  var headers: [String: String] = [:]
  var chunks: [Data] = []
  /// Holds the body until the test lets it go, to cancel a download in flight.
  var gate: AsyncStream<Void>?
}

// URLProtocol requires inherited unchecked Sendable. Added state is Mutex-protected; the client
// belongs to Foundation's protocol callback machinery.
private final class FileStubProtocol: URLProtocol, @unchecked Sendable {
  static let responses = Mutex<[String: StubResponse]>([:])
  static let requests = Mutex<[URLRequest]>([])
  private let work = Mutex<Task<Void, Never>?>(nil)
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let request = self.request
    Self.requests.withLock { $0.append(request) }
    guard let url = request.url, let stub = Self.responses.withLock({ $0[url.path] }),
      let response = HTTPURLResponse(
        url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let task = Task { @Sendable [self] in
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      if let gate = stub.gate { for await _ in gate { break } }
      for chunk in stub.chunks where !Task.isCancelled { client?.urlProtocol(self, didLoad: chunk) }
      if !Task.isCancelled { client?.urlProtocolDidFinishLoading(self) }
    }
    work.withLock { $0 = task }
  }
  override func stopLoading() { work.withLock { $0?.cancel() } }
}

struct FileDownloadTests {
  @Test func unboundedMediaDownloadsAcceptLengthsBeyondTheFormerVideoQuota() async throws {
    let id = UUID().uuidString
    stub(
      "/\(id).mp4",
      StubResponse(
        headers: ["Content-Length": "2147483648", "Content-Type": "video/mp4"],
        chunks: [Data("synthetic".utf8)]))
    let target = try destination()
    defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
    let result = try await downloader().download(
      try #require(URL(string: "https://video.fixture.invalid/\(id).mp4")), to: target,
      maximumBytes: .max)
    #expect(result.byteCount == 9)
  }
  private func downloader() throws -> URLSessionFileDownloader {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FileStubProtocol.self]
    return try URLSessionFileDownloader(configuration: configuration)
  }
  private func destination() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent("download")
  }
  private func stub(_ path: String, _ response: StubResponse) {
    FileStubProtocol.responses.withLock { $0[path] = response }
  }

  @Test func bodiesStreamIntoTheFileWithoutCredentials() async throws {
    let id = UUID().uuidString
    stub(
      "/\(id).mp4",
      StubResponse(
        headers: ["Content-Type": "video/mp4"],
        chunks: [Data("first-".utf8), Data("second-".utf8), Data("third".utf8)]))
    let target = try destination()
    let file = try await downloader().download(
      try #require(URL(string: "https://video.fixture.invalid/\(id).mp4")), to: target,
      maximumBytes: 1024)
    #expect(file.url == target && file.byteCount == 18 && file.contentType == "video/mp4")
    #expect(try Data(contentsOf: target) == Data("first-second-third".utf8))
    let sent = try #require(
      FileStubProtocol.requests.withLock { $0.last { $0.url?.path == "/\(id).mp4" } })
    #expect(sent.value(forHTTPHeaderField: "Cookie") == nil)
    #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
  }

  @Test func refusedStatusesRedirectsAndOversizedBodiesLeaveNoFile() async throws {
    let id = UUID().uuidString
    let cases: [(String, StubResponse, FileDownloadError)] = [
      ("missing", StubResponse(status: 404, chunks: [Data("gone".utf8)]), .http(404)),
      // A redirect is its own status: the file is never fetched from somewhere else.
      (
        "moved", StubResponse(status: 302, headers: ["Location": "https://elsewhere.invalid/x"]),
        .http(302)
      ),
      ("declared", StubResponse(headers: ["Content-Length": "4096"], chunks: []), .tooLarge),
      (
        "streamed", StubResponse(chunks: [Data(count: 600), Data(count: 600)]), .tooLarge
      ),
    ]
    for (name, response, expected) in cases {
      stub("/\(id)-\(name)", response)
      let target = try destination()
      await #expect(throws: expected) {
        try await downloader().download(
          try #require(URL(string: "https://video.fixture.invalid/\(id)-\(name)")), to: target,
          maximumBytes: 1024)
      }
      #expect(!FileManager.default.fileExists(atPath: target.path))
    }
    await #expect(throws: FileDownloadError.insecureURL) {
      try await downloader().download(
        try #require(URL(string: "http://video.fixture.invalid/plain")), to: try destination(),
        maximumBytes: 1024)
    }
  }

  @Test(.timeLimit(.minutes(1))) func cancellingADownloadRemovesItsFile() async throws {
    let id = UUID().uuidString
    let (gate, open) = AsyncStream<Void>.makeStream()
    stub("/\(id)", StubResponse(chunks: [Data("late".utf8)], gate: gate))
    let target = try destination()
    let loader = try downloader()
    let url = try #require(URL(string: "https://video.fixture.invalid/\(id)"))
    let download = Task { try await loader.download(url, to: target, maximumBytes: 1024) }
    while !FileManager.default.fileExists(atPath: target.path) { await Task.yield() }
    download.cancel()
    open.yield(())
    await #expect(throws: (any Error).self) { try await download.value }
    #expect(!FileManager.default.fileExists(atPath: target.path))
  }
}
