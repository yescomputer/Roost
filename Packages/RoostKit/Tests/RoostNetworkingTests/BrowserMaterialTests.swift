import Foundation
import RoostIdentity
import RoostNetworking
import Testing

/// Counts fetches per account; a closed gate holds the next fetch until the test opens it.
private actor MaterialSource {
  private var fetches: [AccountID: Int] = [:]
  private var gate: CheckedContinuation<Void, Never>?
  private var held = false
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func hold() { held = true }
  func fetch(_ account: AccountID) async -> String {
    fetches[account, default: 0] += 1
    let count = fetches[account] ?? 0
    if held {
      held = false
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
      await withCheckedContinuation { gate = $0 }
    }
    return "\(account.userID)-m\(count)"
  }
  func waitForHeldFetch() async {
    if gate != nil { return }
    await withCheckedContinuation { arrivals.append($0) }
  }
  func open() {
    gate?.resume()
    gate = nil
  }
  func count(_ account: AccountID) -> Int { fetches[account] ?? 0 }
}

private struct SyntheticGenerator: TransactionIDGenerating {
  let source: MaterialSource
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> String {
    await source.fetch(owner.id)
  }
  func transactionID(method: String, path: String, material: String) throws -> String {
    "\(material).\(method).\(path)"
  }
}

struct BrowserMaterialTests {
  private let url = URL(string: "https://x.com/i/api/graphql/fixture/Probe?variables=%7B%7D")!
  private let a = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
  private func profile(_ agent: String = "SYNTHETIC-WebKit/1") throws -> BrowserProfile {
    try BrowserProfile(userAgent: agent, acceptLanguage: "en", source: .runtime)
  }

  @Test func materialIsCachedPerAccountAndBrowserProfile() async throws {
    let source = MaterialSource()
    let cache = BrowserMaterialCache(generator: SyntheticGenerator(source: source))
    let first = try await cache.header(method: "get", url: url, owner: a, profile: profile())
    #expect(first == "100001-m1.GET./i/api/graphql/fixture/Probe")
    let other = try await cache.header(method: "GET", url: url, owner: b, profile: profile())
    #expect(try await cache.header(method: "GET", url: url, owner: a, profile: profile()) == first)
    #expect(try await cache.header(method: "GET", url: url, owner: b, profile: profile()) == other)
    #expect(await source.count(a.id) == 1)
    #expect(await source.count(b.id) == 1)

    // A new browser profile is a different material key.
    let upgraded = try await cache.header(
      method: "GET", url: url, owner: a, profile: profile("SYNTHETIC-WebKit/2"))
    #expect(upgraded == "100001-m2.GET./i/api/graphql/fixture/Probe")
    #expect(await source.count(b.id) == 1)
  }

  @Test func concurrentRequestsShareOneFetchAndDiscardedFetchesCannotInstall() async throws {
    let source = MaterialSource()
    let cache = BrowserMaterialCache(generator: SyntheticGenerator(source: source))
    let current = try profile()
    await source.hold()
    let first = Task { try await cache.header(method: "GET", url: url, owner: a, profile: current) }
    await source.waitForHeldFetch()
    let second = Task {
      try await cache.header(method: "GET", url: url, owner: a, profile: current)
    }
    await Task.yield()
    await source.open()
    #expect(try await first.value == second.value)
    #expect(await source.count(a.id) == 1)

    await cache.discard(a.id)
    await source.hold()
    let discarded = Task {
      try await cache.header(method: "GET", url: url, owner: a, profile: current)
    }
    await source.waitForHeldFetch()
    await cache.discard(a.id)
    await source.open()
    await #expect(throws: (any Error).self) { try await discarded.value }
    let next = try await cache.header(method: "GET", url: url, owner: a, profile: current)
    #expect(next == "100001-m3.GET./i/api/graphql/fixture/Probe")
  }
}
