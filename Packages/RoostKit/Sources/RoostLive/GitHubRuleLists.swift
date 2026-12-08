import CryptoKit
public import Foundation
public import RoostDomain
import RoostIdentity
public import RoostNetworking
import RoostPlatform
import Synchronization

/// Rule files from public GitHub repositories (SETTINGS-06). A branch or tag is resolved to its
/// current commit first; the file's size and blob hash are then read at that commit, and only
/// that commit's copy is used, so an update can never mix two versions. The contents response
/// carries a small file's bytes, and a file already pinned to a commit is downloaded at once;
/// either copy is kept for the verification that follows, which still checks its blob hash.
/// Requests carry no account credentials and are never redirected.
public struct GitHubRuleLists: FilterRuleListFetching {
  public static let api = URL(string: "https://api.github.com")!
  public static let raw = URL(string: "https://raw.githubusercontent.com")!
  /// The file's metadata includes its content in Base64 when it is under 1 MB.
  static let metadataBytes = 4 * 1024 * 1024
  private let transport: any HTTPTransport
  private let fetched = FetchedRuleFiles()

  public init(transport: any HTTPTransport) { self.transport = transport }

  public func pin(_ file: GitHubRuleFile, source: FilterRuleSource) async -> Result<
    FilterRuleBundleManifest, GitHubLookupFailure
  > {
    await Self.lookup(file, source: source, transport: transport, fetched: fetched)
  }

  public func verify(_ manifest: FilterRuleBundleManifest, now: Date) async -> Result<
    VerifiedFilterBundle, FilterBundleFailure
  > {
    await FilterRuleBundles.verify(
      manifest, transport: FetchedRuleTransport(base: transport, fetched: fetched), now: now)
  }

  private struct Entry: Decodable {
    let type: String
    let path: String
    let size: Int
    let sha: String
    let content: String?
    let encoding: String?
  }

  @concurrent
  private static func lookup(
    _ file: GitHubRuleFile, source: FilterRuleSource, transport: any HTTPTransport,
    fetched: FetchedRuleFiles
  ) async -> Result<FilterRuleBundleManifest, GitHubLookupFailure> {
    guard file.isValid, !source.id.isEmpty, source.id != FilterRuleSource.local.id else {
      return .failure(.invalidFile)
    }
    let repository = [file.owner, file.repository].map(escape).joined(separator: "/")
    if file.pinsCommit {
      return await pinned(file, source: source, repository: repository, transport, fetched)
    }
    var commit = file.reference
    if !file.pinsCommit {
      let url = URL(
        string: "\(api.absoluteString)/repos/\(repository)/commits/\(path(file.reference))")
      switch await get(url, accept: "application/vnd.github.sha", limit: 128, transport) {
      case .success(let body):
        let text = String(decoding: body, as: UTF8.self)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        guard
          let pinned = GitHubRuleFile(
            owner: file.owner, repository: file.repository, path: file.path, reference: text,
            format: file.format), pinned.pinsCommit
        else { return .failure(.unexpectedResponse) }
        commit = pinned.reference
      case .failure(let failure): return .failure(failure)
      }
    }
    var components = URLComponents(
      string: "\(api.absoluteString)/repos/\(repository)/contents/\(path(file.path))")
    components?.queryItems = [URLQueryItem(name: "ref", value: commit)]
    let entry: Entry
    switch await get(
      components?.url, accept: "application/vnd.github+json", limit: metadataBytes, transport)
    {
    case .success(let body):
      guard let decoded = try? JSONDecoder().decode(Entry.self, from: body) else {
        // A folder is listed as an array of entries.
        let array = body.first { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) } == 0x5B
        return .failure(array ? .notAFile : .unexpectedResponse)
      }
      entry = decoded
    case .failure(let failure): return .failure(failure)
    }
    guard entry.type == "file" else { return .failure(.notAFile) }
    guard entry.path == file.path,
      entry.sha.utf8.count == 40,
      entry.sha.allSatisfy({ $0.isHexDigit && ($0.isNumber || $0.isLowercase) })
    else { return .failure(.unexpectedResponse) }
    guard entry.size > 0 else { return .failure(.empty) }
    guard entry.size <= FilterRuleBundles.maximumResourceBytes else {
      return .failure(.tooLarge)
    }
    guard
      let download = URL(
        string: "\(raw.absoluteString)/\(repository)/\(commit)/\(path(file.path))")
    else { return .failure(.invalidFile) }
    if entry.encoding == "base64", let content = entry.content,
      let body = Data(base64Encoded: content, options: .ignoreUnknownCharacters),
      body.count == entry.size
    {
      fetched.keep(body, for: download)
    }
    return .success(
      FilterRuleBundleManifest(
        source: source, version: commit,
        resources: [
          .init(
            name: file.path, url: download, byteCount: entry.size,
            digest: .gitBlobSHA1(entry.sha), format: file.format)
        ],
        github: file))
  }

  /// A commit-pinned file is downloaded at once; its size and blob hash come from those bytes.
  private static func pinned(
    _ file: GitHubRuleFile, source: FilterRuleSource, repository: String,
    _ transport: any HTTPTransport, _ fetched: FetchedRuleFiles
  ) async -> Result<FilterRuleBundleManifest, GitHubLookupFailure> {
    guard
      let download = URL(
        string: "\(raw.absoluteString)/\(repository)/\(file.reference)/\(path(file.path))")
    else { return .failure(.invalidFile) }
    let body: Data
    switch await get(
      download, accept: "*/*", limit: FilterRuleBundles.maximumResourceBytes + 1, transport)
    {
    case .success(let value): body = value
    case .failure(let failure): return .failure(failure)
    }
    guard !body.isEmpty else { return .failure(.empty) }
    guard body.count <= FilterRuleBundles.maximumResourceBytes else { return .failure(.tooLarge) }
    var object = Data("blob \(body.count)\u{0}".utf8)
    object.append(body)
    fetched.keep(body, for: download)
    return .success(
      FilterRuleBundleManifest(
        source: source, version: file.reference,
        resources: [
          .init(
            name: file.path, url: download, byteCount: body.count,
            digest: .gitBlobSHA1(Insecure.SHA1.hash(data: object).lowercaseHex),
            format: file.format)
        ],
        github: file))
  }

  private static func get(
    _ url: URL?, accept: String, limit: Int, _ transport: any HTTPTransport
  ) async -> Result<Data, GitHubLookupFailure> {
    guard let url else { return .failure(.invalidFile) }
    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue(accept, forHTTPHeaderField: "Accept")
    request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    let response: NetworkResponse
    do {
      response = try await transport.send(request, maximumBytes: limit, priority: .normal)
    } catch is CancellationError {
      return .failure(.cancelled)
    } catch TransportError.responseTooLarge {
      return .failure(.unexpectedResponse)
    } catch let error as URLError where error.code == .cancelled {
      return .failure(.cancelled)
    } catch {
      return .failure(.network)
    }
    switch response.status {
    case 200 where response.url == url: return .success(response.body)
    case 301, 302, 307, 308: return .failure(.moved)
    case 404, 422: return .failure(.notFound)
    case 429: return .failure(.rateLimited)
    case 403
    where response.headers["x-ratelimit-remaining"] == "0" || response.headers["retry-after"] != nil:
      return .failure(.rateLimited)
    default: return .failure(.unexpectedResponse)
    }
  }

  /// Each segment is escaped on its own; the separators stay.
  private static func path(_ value: String) -> String {
    value.split(separator: "/").map { escape(String($0)) }.joined(separator: "/")
  }

  private static func escape(_ segment: String) -> String {
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/;")
    return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
  }
}

/// Rule file bytes already received while pinning, taken once by the verification after it.
final class FetchedRuleFiles: Sendable {
  private let bodies = Mutex<[URL: Data]>([:])
  func keep(_ body: Data, for url: URL) {
    bodies.withLock { values in
      // A handful of recent files at most; an unused copy is simply downloaded again.
      if values.count >= 8 { values.removeAll() }
      values[url] = body
    }
  }
  func take(_ url: URL) -> Data? { bodies.withLock { $0.removeValue(forKey: url) } }
}

/// Serves a kept rule file in place of its download; every other request goes to the network.
struct FetchedRuleTransport: HTTPTransport {
  let base: any HTTPTransport
  let fetched: FetchedRuleFiles
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }
  func send(_ request: URLRequest, maximumBytes: Int, priority: NetworkPriority) async throws
    -> NetworkResponse
  {
    if let url = request.url, let body = fetched.take(url), body.count <= maximumBytes {
      return NetworkResponse(url: url, status: 200, body: body)
    }
    return try await base.send(request, maximumBytes: maximumBytes, priority: priority)
  }
}
