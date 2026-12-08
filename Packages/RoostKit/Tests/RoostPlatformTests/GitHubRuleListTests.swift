import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import Testing

@testable import RoostSynthetic

/// Answers scripted GitHub requests by full URL and records each request's headers.
private actor GitHubHost: HTTPTransport {
  struct Reply {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var redirectedTo: URL?
  }
  private var replies: [String: Reply] = [:]
  private var failing: Set<String> = []
  private(set) var requests: [(url: String, headers: [String: String])] = []

  func serve(_ url: String, _ reply: Reply) { replies[url] = reply }
  func serve(_ url: String, _ body: String, status: Int = 200) {
    replies[url] = Reply(status: status, body: Data(body.utf8))
  }
  func fail(_ url: String) { failing.insert(url) }
  var urls: [String] { requests.map(\.url) }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    let url = try #require(request.url)
    requests.append((url.absoluteString, request.allHTTPHeaderFields ?? [:]))
    if failing.contains(url.absoluteString) { throw URLError(.notConnectedToInternet) }
    let reply = replies[url.absoluteString] ?? Reply(status: 404)
    if reply.body.count > maximumBytes { throw TransportError.responseTooLarge }
    return NetworkResponse(
      url: reply.redirectedTo ?? url, status: reply.status, headers: reply.headers,
      body: reply.body)
  }
}

struct GitHubRuleListTests {
  private let commit = "0123456789abcdef0123456789abcdef01234567"
  private let content = Data("# muted\nspoiler\nleaked plot\n".utf8)
  private let source = FilterRuleSource(id: "github:owner/rules/lists/muted.txt", ordinal: 1)
  private let commitsURL = "https://api.github.com/repos/owner/rules/commits/main"
  private var contentsURL: String {
    "https://api.github.com/repos/owner/rules/contents/lists/muted.txt?ref=\(commit)"
  }
  private var rawURL: String {
    "https://raw.githubusercontent.com/owner/rules/\(commit)/lists/muted.txt"
  }

  private func file(_ reference: String = "main") -> GitHubRuleFile {
    GitHubRuleFile(
      owner: "owner", repository: "rules", path: "lists/muted.txt", reference: reference,
      format: .keywordLines)!
  }

  private func blob(_ data: Data) -> String {
    var object = Data("blob \(data.count)\u{0}".utf8)
    object.append(data)
    return Insecure.SHA1.hash(data: object).lowercaseHex
  }

  private func entry(
    type: String = "file", path: String = "lists/muted.txt", size: Int? = nil, sha: String? = nil
  ) -> String {
    #"{"type":"\#(type)","path":"\#(path)","size":\#(size ?? content.count),"sha":"\#(sha ?? blob(content))","content":"ignored"}"#
  }

  private func servedRepository() async -> GitHubHost {
    let host = GitHubHost()
    await host.serve(commitsURL, "\(commit)\n")
    await host.serve(contentsURL, entry())
    await host.serve(rawURL, .init(body: content))
    return host
  }

  @Test func linksAndFieldsAreReadAsOneFileAtOneRef() throws {
    let link = try #require(
      GitHubRuleFile(link: " https://github.com/Owner/rules/blob/main/lists/muted.txt "))
    #expect(link.owner == "Owner")
    #expect(link.repository == "rules")
    #expect(link.reference == "main")
    #expect(link.path == "lists/muted.txt")
    #expect(link.format == .keywordLines)
    #expect(link.sourceID == "github:owner/rules/lists/muted.txt")
    #expect(!link.pinsCommit)

    let raw = try #require(
      GitHubRuleFile(link: "https://raw.githubusercontent.com/o/r/refs/heads/dev/a/rules.JSON"))
    #expect(raw.reference == "dev")
    #expect(raw.path == "a/rules.JSON")
    #expect(raw.format == .roostJSON)
    #expect(
      GitHubRuleFile(link: "https://github.com/o/r/raw/main/a.json", format: .keywordLines)?
        .format == .keywordLines)

    let pinned = try #require(
      GitHubRuleFile(
        owner: " o ", repository: "r.git-x_1", path: "/a.txt",
        reference: commit.uppercased(), format: .keywordLines))
    #expect(pinned.owner == "o")
    #expect(pinned.path == "a.txt")
    #expect(pinned.reference == commit)
    #expect(pinned.pinsCommit)
    #expect(
      GitHubRuleFile(
        owner: "o", repository: "r", path: "a.txt", reference: "feature/rules",
        format: .keywordLines) != nil)

    for link in [
      "http://github.com/o/r/blob/main/a.txt", "https://gitlab.com/o/r/blob/main/a.txt",
      "https://github.com/o/r/tree/main/a", "https://github.com/o/r/blob/main",
      "https://github.com/o/r/blob/main/../a.txt", "https://github.com/-o/r/blob/main/a.txt",
      "https://github.com/o/../blob/main/a.txt", "not a link",
    ] {
      #expect(GitHubRuleFile(link: link) == nil, "\(link)")
    }
    for reference in ["a..b", "/main", "main/", "a//b", "ma in", ""] {
      #expect(
        GitHubRuleFile(
          owner: "o", repository: "r", path: "a.txt", reference: reference,
          format: .keywordLines) == nil, "\(reference)")
    }
    for path in ["", "a//b.txt", "./a.txt", "a\\b.txt", "a\u{7}.txt"] {
      #expect(
        GitHubRuleFile(
          owner: "o", repository: "r", path: path, reference: "main", format: .keywordLines)
          == nil, "\(path)")
    }
  }

  @Test func manifestsSavedBeforeGitHubListsStillDecode() throws {
    let resource = FilterRuleBundleManifest.Resource(
      name: "a.txt", url: URL(string: rawURL)!, byteCount: 3,
      digest: .gitBlobSHA1(blob(content)), format: .keywordLines)
    let old = FilterRuleBundleManifest(source: source, version: commit, resources: [resource])
    let encoded = try JSONEncoder().encode(old)
    #expect(!String(decoding: encoded, as: UTF8.self).contains(#""github":"#))
    #expect(try JSONDecoder().decode(FilterRuleBundleManifest.self, from: encoded) == old)
    let tracked = FilterRuleBundleManifest(
      source: source, version: commit, resources: [resource], github: file())
    #expect(
      try JSONDecoder().decode(
        FilterRuleBundleManifest.self, from: JSONEncoder().encode(tracked)) == tracked)
  }

  @Test func test_SETTINGS_06_aBranchIsPinnedToOneCommitBeforeTheFileIsVerified() async throws {
    let host = await servedRepository()
    let lists = GitHubRuleLists(transport: host)
    let manifest = try await lists.pin(file(), source: source).get()
    #expect(manifest.version == commit)
    #expect(manifest.github == file())
    #expect(
      manifest.resources == [
        .init(
          name: "lists/muted.txt", url: URL(string: rawURL)!, byteCount: content.count,
          digest: .gitBlobSHA1(blob(content)), format: .keywordLines)
      ])
    let bundle = try await lists.verify(manifest, now: Date(timeIntervalSince1970: 1)).get()
    #expect(bundle.rules.map(\.expression.source) == ["spoiler", "leaked plot"])
    #expect(bundle.rules.map(\.id) == ["lists/muted.txt:2", "lists/muted.txt:3"])
    #expect(bundle.rules.allSatisfy { $0.source == source })

    #expect(await host.urls == [commitsURL, contentsURL, rawURL])
    let requests = await host.requests
    #expect(requests[0].headers["Accept"] == "application/vnd.github.sha")
    #expect(requests[1].headers["Accept"] == "application/vnd.github+json")
    for request in requests {
      #expect(request.headers["Cookie"] == nil)
      #expect(request.headers["Authorization"] == nil)
    }
    #expect(requests[0].headers["X-GitHub-Api-Version"] == "2022-11-28")

    // A commit hash needs no lookup, and the file is read at that commit.
    let direct = GitHubRuleLists(transport: await servedRepository())
    let pinned = try await direct.pin(file(commit), source: source).get()
    #expect(pinned.version == commit)
    #expect(pinned.github?.reference == commit)
  }

  @Test func lookupFailuresKeepTheirReason() async throws {
    func outcome(
      _ file: GitHubRuleFile? = nil, source: FilterRuleSource? = nil,
      _ script: (GitHubHost) async -> Void
    ) async -> GitHubLookupFailure? {
      let host = GitHubHost()
      await host.serve(commitsURL, commit)
      await host.serve(contentsURL, entry())
      await script(host)
      let result = await GitHubRuleLists(transport: host).pin(
        file ?? self.file(), source: source ?? self.source)
      if case .failure(let failure) = result { return failure }
      return nil
    }
    #expect(await outcome { _ in } == nil)
    #expect(await outcome(source: .local) { _ in } == .invalidFile)
    #expect(await outcome { await $0.serve(commitsURL, "", status: 404) } == .notFound)
    #expect(await outcome { await $0.serve(commitsURL, "", status: 422) } == .notFound)
    #expect(await outcome { await $0.serve(commitsURL, "", status: 429) } == .rateLimited)
    #expect(
      await outcome {
        await $0.serve(commitsURL, .init(status: 403, headers: ["X-RateLimit-Remaining": "0"]))
      } == .rateLimited)
    #expect(await outcome { await $0.serve(commitsURL, "", status: 403) } == .unexpectedResponse)
    #expect(await outcome { await $0.serve(commitsURL, "", status: 301) } == .moved)
    #expect(await outcome { await $0.serve(commitsURL, "main") } == .unexpectedResponse)
    #expect(
      await outcome { await $0.serve(commitsURL, String(repeating: "a", count: 200)) }
        == .unexpectedResponse)
    #expect(await outcome { await $0.fail(commitsURL) } == .network)
    #expect(
      await outcome {
        await $0.serve(
          commitsURL,
          .init(body: Data(commit.utf8), redirectedTo: URL(string: "https://example.org/")))
      } == .unexpectedResponse)
    #expect(await outcome { await $0.serve(contentsURL, "[\(entry())]") } == .notAFile)
    #expect(await outcome { await $0.serve(contentsURL, entry(type: "dir")) } == .notAFile)
    #expect(await outcome { await $0.serve(contentsURL, entry(type: "symlink")) } == .notAFile)
    #expect(await outcome { await $0.serve(contentsURL, entry(size: 0)) } == .empty)
    #expect(
      await outcome {
        await $0.serve(contentsURL, entry(size: FilterRuleBundles.maximumResourceBytes + 1))
      } == .tooLarge)
    #expect(
      await outcome { await $0.serve(contentsURL, entry(path: "other.txt")) } == .unexpectedResponse
    )
    #expect(await outcome { await $0.serve(contentsURL, entry(sha: "abc")) } == .unexpectedResponse)
    #expect(await outcome { await $0.serve(contentsURL, "{}") } == .unexpectedResponse)
  }

  @Test func aFileThatDiffersFromItsCommitIsNotUsed() async throws {
    let host = await servedRepository()
    await host.serve(rawURL, .init(body: Data("# muted\nspoiler\nleaked plo7\n".utf8)))
    let lists = GitHubRuleLists(transport: host)
    let manifest = try await lists.pin(file(), source: source).get()
    #expect(
      await lists.verify(manifest, now: Date())
        == .failure(.digestMismatch(resource: "lists/muted.txt")))
  }

  #if DEBUG
    @Test func theSyntheticRepositoryRunsThePinnedPathOffline() async throws {
      let lists = GitHubRuleLists(transport: SyntheticRuleListHost())
      let file = try #require(
        GitHubRuleFile(link: "https://github.com/roost-synthetic/rules/blob/main/muted.txt"))
      let source = FilterRuleSource(id: file.sourceID, ordinal: 1)
      let manifest = try await lists.pin(file, source: source).get()
      #expect(manifest.version == SyntheticRuleListHost.commit)
      let bundle = try await lists.verify(manifest, now: Date()).get()
      #expect(bundle.rules.map(\.expression.source) == ["keyboard reading"])
      let missing = try #require(
        GitHubRuleFile(link: "https://github.com/roost-synthetic/rules/blob/main/other.txt"))
      #expect(await lists.pin(missing, source: source) == .failure(.notFound))
    }
  #endif
}
