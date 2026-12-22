import Foundation
import RoostDomain
import RoostIdentity
import RoostNetworking
import Synchronization
import Testing

@testable import RoostLive

/// What Roost keeps of X's web scripts between launches: read once per published script, and
/// never trusted after X refused it.
struct WebScriptFactsTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "900002"), sessionGeneration: 1)
  private static let bearer =
    String(repeating: "A", count: 21) + String(repeating: "SYNTHETIC", count: 4)
  private static let base = "https://abs.twimg.com/responsive-web/client-web/"

  private static func profile() throws -> BrowserProfile {
    try BrowserProfile(userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
  }

  private static func directory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-script-facts-" + UUID().uuidString)
  }

  /// A home page with one main script, one transaction script and usable loading frames.
  private static func page(main: String, ondemand: String) -> String {
    let d = { (frame: Int) -> String in
      "M0,0,0,0,"
        + (0..<16).map { row in
          (0..<11).map { String((frame * 100 + row * 10 + $0 * 3) % 256) }.joined(separator: " ")
        }.joined(separator: "C")
    }
    let frames = (0..<4).map {
      "<svg id=\"loading-x-anim-\($0)\"><path d=\"M0,0\"></path><path d=\"\(d($0))\"></path></svg>"
    }.joined()
    let key = Data((1...48).map { UInt8($0) }).base64EncodedString()
    return "<meta name=\"twitter-site-verification\" content=\"\(key)\" />" + frames
      + "<script src=\"\(base)main.\(main).js\"></script>"
      + "<script src=\"\(base)ondemand.s.\(ondemand)a.js\"></script>"
  }

  private final class Pages: WebClientPageLoading {
    let reads = Mutex<[String]>([])
    let page: String
    init(_ page: String) { self.page = page }
    func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String { page }
    func script(_ url: URL, profile: BrowserProfile) async throws -> String {
      reads.withLock { $0.append(url.lastPathComponent) }
      return url.lastPathComponent.hasPrefix("main")
        ? "auth(\"Bearer \(bearer)\")" : "(z[5],16)(z[12],16)(z[7],16)(z[3],16)"
    }
    var scripts: [String] { reads.withLock { $0.sorted() } }
  }

  /// One launch: the token and the transaction material, as the first request needs them.
  @discardableResult private func launch(_ pages: Pages, in directory: URL?) async throws
    -> (cache: WebClientMaterialCache, material: XClientTransactionMaterial)
  {
    let facts = WebScriptFacts(directory: directory)
    let cache = WebClientMaterialCache(pages: pages, facts: facts)
    let token = try await cache.material(for: Self.owner, profile: Self.profile()).bearer
    #expect(token == Self.bearer)
    let material = try await LiveTransactionGenerator(pages: cache, facts: facts)
      .material(for: Self.owner, profile: Self.profile())
    return (cache, material)
  }

  @Test func aLaterLaunchReadsNoScriptUntilXPublishesAnother() async throws {
    let directory = Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = Pages(Self.page(main: "0a1b2c3d", ondemand: "4e5f6a7"))
    let read = try await launch(first, in: directory)
    #expect(first.scripts == ["main.0a1b2c3d.js", "ondemand.s.4e5f6a7a.js"])

    let second = Pages(first.page)
    let kept = try await launch(second, in: directory)
    #expect(second.scripts.isEmpty)
    #expect(kept.material == read.material)

    let published = Pages(Self.page(main: "99887766", ondemand: "4e5f6a7"))
    try await launch(published, in: directory)
    #expect(published.scripts == ["main.99887766.js"])
  }

  @Test func aRefusedSessionReadsTheScriptsAgain() async throws {
    let directory = Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let pages = Pages(Self.page(main: "0a1b2c3d", ondemand: "4e5f6a7"))
    try await launch(pages, in: directory)
    let next = Pages(pages.page)
    let launched = try await launch(next, in: directory)
    _ = try await launched.cache.refreshHomePage(owner: Self.owner, profile: Self.profile())
    #expect(next.scripts == ["main.0a1b2c3d.js"])
  }

  @Test func aDamagedFileAndUnlikelyValuesReadAsNothing() async throws {
    let directory = Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let main = try #require(URL(string: Self.base + "main.0a1b2c3d.js"))
    let file = directory.appendingPathComponent(WebScriptFacts.fileName)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for text in [
      "{", "[]",
      #"{"\#(main.absoluteString)":{"bearer":"not a token\r\nCookie: x","indices":[500],"used":0}}"#,
    ] {
      try Data(text.utf8).write(to: file)
      let facts = WebScriptFacts(directory: directory)
      #expect(await facts.bearer(for: main) == nil)
      #expect(await facts.indices(for: main) == nil)
    }
  }

  @Test func onlyScriptsNamedByTheirContentAreKeptAndOnlyAFew() async throws {
    let facts = WebScriptFacts(directory: nil)
    let unnamed = try #require(
      URL(string: "https://abs.twimg.com/x-web/x-web/entry-client.js"))
    await facts.remember(bearer: Self.bearer, for: unnamed)
    #expect(await facts.bearer(for: unnamed) == nil)

    let directory = Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
    let kept = WebScriptFacts(directory: directory) {
      clock.withLock {
        $0 += 60
        return $0
      }
    }
    let scripts = try (0..<9).map {
      try #require(URL(string: Self.base + "main.0a1b2c3\($0).js"))
    }
    for script in scripts { await kept.remember(bearer: Self.bearer, for: script) }
    let reopened = WebScriptFacts(directory: directory)
    #expect(await reopened.bearer(for: scripts[0]) == nil)
    #expect(await reopened.bearer(for: scripts[8]) == Self.bearer)
  }
}
