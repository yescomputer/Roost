import Foundation
import RoostDomain
import RoostIdentity
import RoostNetworking
import Testing

@testable import RoostLive
@testable import RoostPlatform

/// The D3 generator over synthetic pages: the home document embeds the reference verification key
/// and loading frames plus the on-demand script URL; the script carries the key-byte indices. The
/// same golden vectors as `XClientTransactionTests` are reproduced end to end, including through
/// the `BrowserMaterialCache` domain. The separate live golden
/// check and native WebKit comparisons prove agreement beyond these synthetic vectors.
struct TransactionGeneratorTests {
  static let key: [UInt8] = Array(1...48)
  static let epoch = 1_682_924_400_000
  static let ondemandURL =
    "https://abs.twimg.com/responsive-web/client-web/ondemand.s.abcdef0123a.js"
  static let indicesScript = "(z[5],16)(z[12],16)(z[7],16)(z[3],16)"
  static let goldenAnimation = "0360c51eb851eb8520a3d70a3d70a3d80a3d70a3d70a3d80c51eb851eb85200"
  static let goldenHeader =
    "KisoKS4vLC0iIyAhJickJTo7ODk+Pzw9MjMwMTY3NDUKCwgJDg8MDQIDAAEGBwQFGhMaKirPktHiT0ZoUJ9E6tYfKSXaKQ"

  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private func profile() throws -> BrowserProfile {
    try BrowserProfile(userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
  }

  /// The home document the reference computed from: the key meta, the four frames, and the
  /// on-demand script URL (present unless `ondemand` is false, to exercise the missing case).
  private static func home(ondemand: Bool = true) -> String {
    func d(_ frame: Int) -> String {
      let rows = (0..<16).map { row in
        (0..<11).map { column in String((frame * 100 + row * 10 + column * 3) % 256) }
          .joined(separator: " ")
      }
      return "M0,0,0,0," + rows.joined(separator: "C")
    }
    func svg(_ index: Int) -> String {
      "<svg id=\"loading-x-anim-\(index)\"><path d=\"M0,0\"></path>"
        + "<path d=\"\(d(index))\"></path></svg>"
    }
    let script = ondemand ? "<script src=\"\(ondemandURL)\" nonce=\"n\"></script>" : ""
    return "<html><head>"
      + "<meta name=\"twitter-site-verification\" content=\"\(Data(key).base64EncodedString())\" />"
      + script + "</head><body>" + (0..<4).map(svg).joined() + "</body></html>"
  }

  private struct StubPages: WebClientPageLoading {
    let home: String
    let ondemand: String
    func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String { home }
    func script(_ url: URL, profile: BrowserProfile) async throws -> String { ondemand }
  }

  private actor SharedPages: WebClientPageLoading {
    static let main = "https://abs.twimg.com/responsive-web/client-web/main.0123abcd.js"
    private(set) var pageLoads = 0
    private(set) var scriptLoads: [URL] = []
    func homePage(owner: AccountRef, profile: BrowserProfile) -> String {
      pageLoads += 1
      return TransactionGeneratorTests.home() + "<script src=\"\(Self.main)\"></script>"
    }
    func script(_ url: URL, profile: BrowserProfile) -> String {
      scriptLoads.append(url)
      if url.absoluteString == Self.main {
        return #"x="Bearer AAAAAAAAAAAAAAAAAAAAASYNTHETIC%3DWebClient01234567890123456789";"#
      }
      return TransactionGeneratorTests.indicesScript
    }
  }

  private func generator(home: String = home()) -> LiveTransactionGenerator {
    LiveTransactionGenerator(
      pages: StubPages(home: home, ondemand: Self.indicesScript),
      now: { Self.epoch + 12_345_678 }, random: { 0x2a })
  }

  @Test func materialFromAnotherAccountIsRejected() async throws {
    let wrongAccount =
      Self.home() + #"<script>window.__INITIAL_STATE__={"session":{"user_id":"999999"}};</script>"#
    await #expect(throws: WebClientMaterialError.accountMismatch) {
      try await generator(home: wrongAccount).material(for: owner, profile: profile())
    }
  }

  @Test func theMissingOnDemandScriptFailsWithoutSendingAHeader() async throws {
    let generator = generator(home: Self.home(ondemand: false))
    await #expect(throws: WebClientMaterialError.missingScript) {
      try await generator.material(for: owner, profile: profile())
    }
  }

  @Test func dynamicScriptIsResolvedFromThePagesChunkMaps() throws {
    let main = "https://abs.twimg.com/responsive-web/client-web-legacy/main.12345678a.js"
    let runtime = """
      <script src="\(main)"></script>
      <script>e.u=n=>({42:"ondemand.s",43:"other"}[n]||n)+"."+
      {42:"abcdef0123",43:"99999999"}[n]+"a.js";</script>
      """
    #expect(
      try WebClientDocument.ondemandScript(in: runtime).absoluteString
        == "https://abs.twimg.com/responsive-web/client-web-legacy/ondemand.s.abcdef0123a.js")
    #expect(throws: WebClientMaterialError.ambiguousScript) {
      try WebClientDocument.ondemandScript(in: runtime + #"{44:"ondemand.s"}"#)
    }
    #expect(throws: WebClientMaterialError.ambiguousScript) {
      try WebClientDocument.ondemandScript(in: runtime + #"{42:"dddddddd"}"#)
    }
    #expect(throws: WebClientMaterialError.missingScript) {
      try WebClientDocument.ondemandScript(
        in: runtime.replacingOccurrences(of: "abcdef0123", with: "not-a-hash"))
    }
  }

  /// The material parses the golden key frames and indices, and the cache domain derives the
  /// same golden header from the URL's path.
  @Test func theCacheDomainReproducesTheHeader() async throws {
    let material = try await generator().material(for: owner, profile: profile())
    #expect(material.key == Self.key)
    #expect(material.animationKey == Self.goldenAnimation)
    let cache = BrowserMaterialCache(generator: generator())
    let url = URL(string: "https://x.com/i/api/graphql/abc/HomeTimeline")!
    let header = try await cache.header(method: "get", url: url, owner: owner, profile: profile())
    #expect(header == Self.goldenHeader)
    // The value is printable ASCII, as the cache requires of every header.
    #expect(header.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 32 && $0.value < 127 })
  }

  @Test func webAndTransactionCachesShareTheHomeDocument() async throws {
    let pages = SharedPages()
    let web = WebClientMaterialCache(pages: pages)
    let transactions = BrowserMaterialCache(
      generator: LiveTransactionGenerator(
        pages: web, now: { Self.epoch + 12_345_678 }, random: { 0x2a }))
    let url = URL(string: "https://x.com/i/api/graphql/abc/HomeTimeline")!
    async let bearer = web.material(for: owner, profile: profile())
    async let header = transactions.header(
      method: "GET", url: url, owner: owner, profile: profile())
    let (material, value) = try await (bearer, header)
    #expect(material.sessionUserID == nil)
    #expect(value == Self.goldenHeader)
    _ = try await web.material(for: owner, profile: profile())
    #expect(
      try await transactions.header(method: "GET", url: url, owner: owner, profile: profile())
        == value)
    #expect(await pages.pageLoads == 1)
    #expect(await pages.scriptLoads.count == 2)
    #expect(await pages.scriptLoads.filter { $0.absoluteString == SharedPages.main }.count == 1)
  }

  @Test func xWebEntryClientResolvesTransactionPreloadModuleAndReproducesGoldenHeader() async throws
  {
    let entryURL = "https://abs.twimg.com/x-web/x-web/entry-client-abc123.js"
    let moduleURL = "https://abs.twimg.com/x-web/x-web/chunks/tx-module-999.js"
    let xWebHome =
      Self.home(ondemand: false) + #"<script type="module" src="\#(entryURL)"></script>"#
    let entryJS = """
      const loadTx = () => import("./chunks/tx-module-999.js");
      registerHeader("x-botox-client-transaction-id", preload() { loadTx() });
      """

    actor EntryPages: WebClientPageLoading {
      let html: String
      let entryURL: String
      let entryJS: String
      let moduleURL: String
      let indicesJS: String
      private(set) var requestedScripts: [String] = []
      init(html: String, entryURL: String, entryJS: String, moduleURL: String, indicesJS: String) {
        self.html = html
        self.entryURL = entryURL
        self.entryJS = entryJS
        self.moduleURL = moduleURL
        self.indicesJS = indicesJS
      }
      func homePage(owner: AccountRef, profile: BrowserProfile) -> String { html }
      func script(_ url: URL, profile: BrowserProfile) throws -> String {
        requestedScripts.append(url.absoluteString)
        if url.absoluteString == entryURL { return entryJS }
        if url.absoluteString == moduleURL { return indicesJS }
        throw WebClientMaterialError.missingScript
      }
    }

    let pages = EntryPages(
      html: xWebHome, entryURL: entryURL, entryJS: entryJS, moduleURL: moduleURL,
      indicesJS: Self.indicesScript)
    let generator = LiveTransactionGenerator(
      pages: pages, now: { Self.epoch + 12_345_678 }, random: { 0x2a })
    let material = try await generator.material(for: owner, profile: profile())
    #expect(material.animationKey == Self.goldenAnimation)
    let header = try generator.transactionID(
      method: "GET", path: "/i/api/graphql/abc/HomeTimeline", material: material)
    #expect(header == Self.goldenHeader)
    #expect(await pages.requestedScripts == [entryURL, moduleURL])

    // Cross-origin dynamic import in entry-client must be rejected.
    let hostileEntry = """
      const loadTx = () => import("https://evil.example/tx.js");
      registerHeader("x-botox-client-transaction-id", preload() { loadTx() });
      """
    #expect(throws: WebClientMaterialError.missingScript) {
      _ = try WebClientDocument.transactionModuleURL(
        in: hostileEntry, base: URL(string: entryURL)!)
    }
  }

  @Test func splitEntryResolvesOnlyTheLocalMiddlewareModule() async throws {
    actor Pages: WebClientPageLoading {
      let html: String
      let scripts: [URL: String]
      private(set) var loaded: [URL] = []
      init(html: String, scripts: [URL: String]) {
        self.html = html
        self.scripts = scripts
      }
      func homePage(owner: AccountRef, profile: BrowserProfile) -> String { html }
      func script(_ url: URL, profile: BrowserProfile) throws -> String {
        loaded.append(url)
        guard let source = scripts[url] else { throw WebClientMaterialError.missingScript }
        return source
      }
    }
    let base = try #require(URL(string: "https://abs.twimg.com/x-web/x-web/"))
    let entry = base.appendingPathComponent("entry-client-synthetic.js")
    let dynamic = base.appendingPathComponent("assets/startup-dynamic-abcdef.js")
    let chunk = base.appendingPathComponent("assets/01234abc.js")
    let middleware = """
      const load=()=>import(`./01234abc.js`).then(e=>e.default());
      function apply(h,v){h.set(`x-client-transaction-id`,v)}
      """
    let pages = Pages(
      html: Self.home(ondemand: false) + "<script src=\"\(entry.absoluteString)\"></script>",
      scripts: [
        entry: #"import{x}from"./assets/startup-dynamic-abcdef.js";"#,
        dynamic: middleware, chunk: Self.indicesScript,
      ])
    let material = try await LiveTransactionGenerator(pages: pages).material(
      for: owner, profile: profile())
    #expect(material.animationKey == Self.goldenAnimation)
    #expect(await pages.loaded == [entry, dynamic, chunk])
    for invalid in ["../01234abc.js", "https://other.invalid/01234abc.js", "./01234abc.js?q"] {
      #expect(throws: WebClientMaterialError.missingScript) {
        try WebClientDocument.middlewareScript(
          in: middleware.replacingOccurrences(of: "./01234abc.js", with: invalid), base: dynamic)
      }
    }
    #expect(throws: WebClientMaterialError.ambiguousScript) {
      try WebClientDocument.middlewareScript(
        in: middleware + middleware.replacingOccurrences(of: "01234abc", with: "abcdef12"),
        base: dynamic)
    }
  }

}
