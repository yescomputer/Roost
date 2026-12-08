import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import Testing

/// Serves scripted bodies per URL and can hold one request until released.
private actor RuleHost: HTTPTransport {
  private var bodies: [URL: Data] = [:]
  private var statuses: [URL: Int] = [:]
  private var failing: Set<URL> = []
  private var held: URL?
  private var waiting: CheckedContinuation<Void, Never>?
  private var entered: CheckedContinuation<Void, Never>?
  private(set) var requested: [URL] = []

  func serve(_ url: URL, _ body: Data, status: Int = 200) {
    failing.remove(url)
    bodies[url] = body
    statuses[url] = status
  }
  func fail(_ url: URL) { failing.insert(url) }
  func hold(_ url: URL) { held = url }
  func waitUntilHeld() async {
    if waiting != nil { return }
    await withCheckedContinuation { entered = $0 }
  }
  func release() {
    held = nil
    waiting?.resume()
    waiting = nil
  }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    let url = try #require(request.url)
    requested.append(url)
    if url == held {
      await withCheckedContinuation { continuation in
        waiting = continuation
        entered?.resume()
        entered = nil
      }
    }
    if failing.contains(url) { throw URLError(.networkConnectionLost) }
    let body = bodies[url] ?? Data()
    if body.count > maximumBytes { throw TransportError.responseTooLarge }
    return NetworkResponse(url: url, status: statuses[url] ?? 404, body: body)
  }
}

struct FilterRuleBundleTests {
  private let source = FilterRuleSource(id: "community-list", ordinal: 1)
  private let listURL = URL(string: "https://raw.example.org/owner/rules/abc123/list.json")!
  private let wordsURL = URL(string: "https://raw.example.org/owner/rules/abc123/words.txt")!

  private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).lowercaseHex
  }

  private func blob(_ data: Data) -> String {
    var object = Data("blob \(data.count)\u{0}".utf8)
    object.append(data)
    return Insecure.SHA1.hash(data: object).lowercaseHex
  }

  private func manifest(version: String, list: Data, words: Data, wordsDigest: String? = nil)
    -> FilterRuleBundleManifest
  {
    FilterRuleBundleManifest(
      source: source, version: version,
      resources: [
        .init(
          name: "list.json", url: listURL, byteCount: list.count, digest: .sha256(sha256(list)),
          format: .roostJSON),
        .init(
          name: "words.txt", url: wordsURL, byteCount: words.count,
          digest: .gitBlobSHA1(wordsDigest ?? blob(words)), format: .keywordLines),
      ])
  }

  private let list = Data(
    #"{"format":1,"rules":[{"id":"crypto","kind":"pattern","source":"\\d+x gains","priority":3},{"id":"bot","kind":"keyword","source":"spam_bot","fields":["authorHandle"],"action":"warn"}]}"#
      .utf8)
  private let words = Data("# muted words\nspoiler\n\n  giveaway  \n".utf8)

  @Test func test_SETTINGS_06_verifiedBundlesCommitAndEveryFailureKeepsThePreviousVersion()
    async throws
  {
    let host = RuleHost()
    await host.serve(listURL, list)
    await host.serve(wordsURL, words)
    let bundles = FilterRuleBundles(transport: host)
    let first = try await bundles.update(manifest(version: "abc123", list: list, words: words))
      .get()
    #expect(first.rules.map(\.id) == ["crypto", "bot", "words.txt:2", "words.txt:4"])
    #expect(first.rules.map(\.order) == [0, 1, 2, 3])
    #expect(first.rules.allSatisfy { $0.source == source })
    let set = try FilterRuleSet.compile(await bundles.rules).get()
    #expect(set.decision(FilterSubject(text: "10x gains today"))?.rule.id == "crypto")
    #expect(
      set.decision(FilterSubject(text: "hi", authorHandle: "spam_bot"))?.rule.action == .warn)
    #expect(set.decision(FilterSubject(text: "A GIVEAWAY"))?.rule.id == "words.txt:4")

    // Each failing step leaves version abc123 in place and records why.
    let changed = Data("spoiler\nleak\n".utf8)
    let failures: [(FilterRuleBundleManifest, FilterBundleFailure)] = [
      // The resource changed after the manifest was pinned: its size and digest disagree.
      (manifest(version: "def456", list: list, words: words), .sizeMismatch(resource: "words.txt")),
      (
        manifest(
          version: "def456", list: list, words: changed,
          wordsDigest: String(repeating: "0", count: 40)),
        .digestMismatch(resource: "words.txt")
      ),
    ]
    await host.serve(wordsURL, changed)
    for (next, expected) in failures {
      let result = await bundles.update(next)
      #expect(result == .failure(expected))
      #expect(await bundles.bundle(for: source.id)?.manifest.version == "abc123")
      #expect(await bundles.failures[source.id] == expected)
    }
    await host.fail(listURL)
    #expect(
      await bundles.update(manifest(version: "def456", list: list, words: changed))
        == .failure(.download(resource: "list.json")))
    let emptyList = manifest(version: "def456", list: Data("{}".utf8), words: changed)
    await host.serve(listURL, Data("{}".utf8))
    #expect(
      await bundles.update(emptyList) == .failure(.invalidContent(resource: "list.json")))
    // A rule that would hide everything rejects the whole bundle.
    let greedy = Data(#"{"format":1,"rules":[{"id":"all","kind":"pattern","source":".*"}]}"#.utf8)
    await host.serve(listURL, greedy)
    let rejected = await bundles.update(manifest(version: "def456", list: greedy, words: changed))
    #expect(
      rejected
        == .failure(
          .rejectedRules([
            FilterRuleRejectionReport(source: source.id, rule: "all", reason: .matchesEmptyText)
          ])))
    #expect(await bundles.bundle(for: source.id)?.manifest.version == "abc123")
    // A redirect or any non-200 status is a failed download, never followed.
    await host.serve(listURL, list, status: 302)
    #expect(
      await bundles.update(manifest(version: "def456", list: list, words: changed))
        == .failure(.download(resource: "list.json")))

    await host.serve(listURL, list)
    let second = try await bundles.update(manifest(version: "def456", list: list, words: changed))
      .get()
    #expect(second.rules.map(\.id) == ["crypto", "bot", "words.txt:1", "words.txt:2"])
    #expect(await bundles.failures[source.id] == nil)
    #expect(await bundles.bundle(for: source.id)?.manifest.version == "def456")
  }

  @Test func manifestsOnlyNameHTTPSResourcesWithBoundedSizesAndWellFormedDigests() async {
    let host = RuleHost()
    let bundles = FilterRuleBundles(transport: host)
    let insecure = FilterRuleBundleManifest(
      source: source, version: "abc123",
      resources: [
        .init(
          name: "list.json", url: URL(string: "http://raw.example.org/list.json")!,
          byteCount: list.count, digest: .sha256(sha256(list)), format: .roostJSON)
      ])
    let oversized = FilterRuleBundleManifest(
      source: source, version: "abc123",
      resources: [
        .init(
          name: "list.json", url: listURL, byteCount: FilterRuleBundles.maximumResourceBytes + 1,
          digest: .sha256(sha256(list)), format: .roostJSON)
      ])
    let uppercase = FilterRuleBundleManifest(
      source: source, version: "abc123",
      resources: [
        .init(
          name: "list.json", url: listURL, byteCount: list.count,
          digest: .sha256(sha256(list).uppercased()), format: .roostJSON)
      ])
    let unpinned = FilterRuleBundleManifest(source: source, version: "", resources: [])
    for manifest in [insecure, oversized, uppercase, unpinned] {
      #expect(await bundles.update(manifest) == .failure(.invalidManifest))
    }
    #expect(await host.requested.isEmpty)
  }

  @Test func aNewerUpdateSupersedesAnOlderOneStillDownloading() async throws {
    let host = RuleHost()
    await host.serve(listURL, list)
    await host.serve(wordsURL, words)
    await host.hold(listURL)
    let bundles = FilterRuleBundles(transport: host)
    let older = Task { await bundles.update(manifest(version: "abc123", list: list, words: words)) }
    await host.waitUntilHeld()
    let words2 = Data("leak\n".utf8)
    let newWords = URL(string: "https://raw.example.org/owner/rules/def456/words.txt")!
    await host.serve(newWords, words2)
    let newer = FilterRuleBundleManifest(
      source: source, version: "def456",
      resources: [
        .init(
          name: "words.txt", url: newWords, byteCount: words2.count,
          digest: .sha256(sha256(words2)), format: .keywordLines)
      ])
    let result = await bundles.update(newer)
    #expect(try result.get().manifest.version == "def456")
    await host.release()
    #expect(await older.value == .failure(.superseded))
    #expect(await bundles.bundle(for: source.id)?.manifest.version == "def456")
    #expect(await bundles.failures[source.id] == nil)
  }
}
