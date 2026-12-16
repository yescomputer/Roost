import Foundation
import RoostDomain
import RoostIdentity
import RoostNetworking
import Synchronization
import Testing

@testable import RoostLive
@testable import RoostPlatform

private actor SyntheticPages: WebClientPageLoading {
  var page: String
  var scriptText = syntheticBearerScript
  private var modules: [URL: String] = [:]
  func set(module: URL, source: String) { modules[module] = source }
  private(set) var pageLoads = 0
  private(set) var cancelledPageLoads = 0
  private(set) var scriptLoads: [URL] = []
  private var gate: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  private var holding = false
  private var failure: URLError?
  init(page: String) { self.page = page }
  func hold() { holding = true }
  func release() {
    holding = false
    gate?.resume()
    gate = nil
  }
  func set(page: String) { self.page = page }
  func set(script: String) { scriptText = script }
  func set(failure: URLError?) { self.failure = failure }
  func waitForHeldPage() async {
    if gate != nil { return }
    await withCheckedContinuation { arrivals.append($0) }
  }
  func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String {
    pageLoads += 1
    let captured = page
    if holding {
      holding = false
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
      await withCheckedContinuation { gate = $0 }
    }
    if Task.isCancelled { cancelledPageLoads += 1 }
    if let failure { throw failure }
    return captured
  }
  func script(_ url: URL, profile: BrowserProfile) async throws -> String {
    scriptLoads.append(url)
    return modules[url] ?? scriptText
  }
}

#if DEBUG
  extension WebClientMaterialCache {
    fileprivate func debugFlightObservations() -> AsyncStream<DebugFlightStatistics> {
      let pair = AsyncStream<DebugFlightStatistics>.makeStream(bufferingPolicy: .bufferingNewest(1))
      observeFlights { [continuation = pair.continuation] in continuation.yield($0) }
      return pair.stream
    }
  }

  private actor HeldPages: WebClientPageLoading {
    private let gates: [Int: SharedReadCancellationGate]
    nonisolated let entered: AsyncStream<Int>
    private let enteredContinuation: AsyncStream<Int>.Continuation
    private(set) var pageLoads = 0
    private(set) var scriptLoads: [URL] = []
    private let pageText: String
    private let scriptText = syntheticBearerScript

    init(page: String, gates: [Int: SharedReadCancellationGate]) {
      pageText = page
      self.gates = gates
      let pair = AsyncStream<Int>.makeStream()
      entered = pair.stream
      enteredContinuation = pair.continuation
    }

    func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String {
      pageLoads += 1
      let load = pageLoads
      let captured = pageText
      enteredContinuation.yield(load)
      if let gate = gates[load] { await gate.wait() }
      return captured
    }

    func script(_ url: URL, profile: BrowserProfile) async throws -> String {
      scriptLoads.append(url)
      return scriptText
    }
  }
#endif

struct WebClientMaterialTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private func profile(_ agent: String = "SYNTHETIC-WebKit/1") throws -> BrowserProfile {
    try BrowserProfile(userAgent: agent, acceptLanguage: "en", source: .runtime)
  }

  @Test func documentDiagnosticsKeepOnlyCountsAndFixedCategories() throws {
    let secret = "SYNTHETIC-PRIVATE-VALUE"
    let body =
      syntheticHomePage() + #"<meta http-equiv="refresh" content="0;url=/home?private="#
      + secret + #""><script>location.replace('/home');</script>"# + secret
    let report = WebClientDocument.report(
      NetworkResponse(
        url: URL(string: "https://x.com/account/access?private=" + secret)!, status: 200,
        headers: ["Content-Type": "text/html", "Set-Cookie": secret], body: Data(body.utf8)))
    #expect(report.route == .accountAccess)
    #expect(report.httpStatus == 200 && report.htmlContentType)
    #expect(report.initialStateMarker && report.recognizedMainScripts == 1)
    #expect(report.scriptTags == 3 && report.metaRefresh && report.locationNavigation)
    let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
    #expect(
      !encoded.contains(secret) && !encoded.contains("https://") && !encoded.contains("100001"))
    #expect(
      WebClientDocument.report(
        NetworkResponse(
          url: URL(string: "https://x.com/" + secret)!, status: 200, body: Data())
      ).route == .other)
  }

  @Test func rawTransportFailuresHaveAValueFreeReport() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let failure = URLError(
      .secureConnectionFailed,
      userInfo: [
        NSURLErrorFailingURLErrorKey: URL(string: "https://example.invalid/SYNTHETIC-PRIVATE")!
      ])
    await pages.set(failure: failure)
    let reports = Mutex<[WebClientMaterialReport]>([])
    let cache = WebClientMaterialCache(
      pages: pages,
      report: { report in
        if let value = report as? WebClientMaterialReport { reports.withLock { $0.append(value) } }
      })
    await #expect(throws: URLError.self) {
      try await cache.material(for: owner, profile: profile())
    }
    #expect(reports.withLock { $0.map(\.outcome) } == [.requestFailed])
    let result = RequestOutcome.describe(failure)
    #expect(result.outcome == "transport-tls" && result.status == nil && result.codes.isEmpty)
    let encoded = String(decoding: try JSONEncoder().encode(reports.withLock { $0 }), as: UTF8.self)
    #expect(!encoded.contains("SYNTHETIC-PRIVATE") && !encoded.contains("example.invalid"))
    #expect(
      RequestOutcome.describe(TransportError.responseTooLarge).outcome == "transport-tooLarge")
  }

  @Test func pagesYieldOneScriptOneTokenAndTheSessionUser() throws {
    let text = syntheticHomePage()
    #expect(try WebClientDocument.mainScript(in: text) == syntheticScriptURL)
    #expect(WebClientDocument.sessionUserID(in: text) == "100001")
    #expect(WebClientDocument.sessionUserID(in: syntheticHomePage(user: nil)) == nil)
    #expect(WebClientDocument.sessionUserID(in: syntheticHomePage(user: "12a")) == nil)
    #expect(throws: WebClientMaterialError.missingScript) {
      try WebClientDocument.mainScript(in: syntheticHomePage(scripts: []))
    }
    let other = URL(string: "https://abs.twimg.com/responsive-web/client-web/main.99999999a.js")!
    #expect(throws: WebClientMaterialError.ambiguousScript) {
      try WebClientDocument.mainScript(in: syntheticHomePage(scripts: [syntheticScriptURL, other]))
    }
    // The same script named twice is still one script.
    #expect(
      try WebClientDocument.mainScript(
        in: syntheticHomePage(scripts: [syntheticScriptURL, syntheticScriptURL]))
        == syntheticScriptURL)
    #expect(
      try WebClientDocument.bearer(in: #"a="Bearer "# + syntheticBearer + #"";"#) == syntheticBearer
    )
    #expect(throws: WebClientMaterialError.missingBearer) {
      try WebClientDocument.bearer(in: #"a="Bearer short";"#)
    }
    #expect(throws: WebClientMaterialError.ambiguousBearer) {
      try WebClientDocument.bearer(
        in: #"a="Bearer "# + syntheticBearer + #"";b="Bearer "# + syntheticBearer + "X" + #"";"#)
    }
  }

  @Test func splitEntryLoadsOneStartupModuleAndCachesIt() async throws {
    let entry = try #require(
      URL(string: "https://abs.twimg.com/x-web/x-web/entry-client-abc123.js"))
    let module = entry.deletingLastPathComponent().appendingPathComponent(
      "assets/startup-abc123.js")
    let pages = SyntheticPages(page: syntheticHomePage(scripts: [entry]))
    await pages.set(
      script: """
        import{a}from"./assets/startup-vendor-aaa111.js";
        import{b}from"./assets/startup-abc123.js";
        import {c} from './assets/startup-abc123.js';
        """)
    await pages.set(module: module, source: "const a=`Bearer ${x}`,b=`Bearer \(syntheticBearer)`")
    let cache = WebClientMaterialCache(pages: pages)
    let material = try await cache.material(for: owner, profile: profile())
    #expect(material.bearer == syntheticBearer)
    #expect(material.scriptURL == entry)
    _ = try await cache.material(for: owner, profile: profile())
    #expect(await pages.scriptLoads == [entry, module])
  }

  @Test func splitEntryRejectsUntrustedAndAmbiguousImports() async throws {
    let entry = try #require(
      URL(string: "https://abs.twimg.com/x-web/x-web/entry-client-abc123.js"))
    for path in [
      "https://other.invalid/assets/startup-abc123.js", "../assets/startup-abc123.js",
      "./assets/startup-abc123.js?next", "./assets/startup-dynamic-abc123.js",
    ] {
      let pages = SyntheticPages(page: syntheticHomePage(scripts: [entry]))
      await pages.set(script: "import{x}from\"\(path)\"")
      let cache = WebClientMaterialCache(pages: pages)
      await #expect(throws: WebClientMaterialError.missingBearer) {
        try await cache.material(for: owner, profile: profile())
      }
      #expect(await pages.scriptLoads == [entry])
    }
    let pages = SyntheticPages(page: syntheticHomePage(scripts: [entry]))
    await pages.set(
      script: """
        import{x}from"./assets/startup-abc123.js";import{y}from"./assets/startup-123abc.js";
        """)
    let cache = WebClientMaterialCache(pages: pages)
    await #expect(throws: WebClientMaterialError.ambiguousScript) {
      try await cache.material(for: owner, profile: profile())
    }
    #expect(await pages.scriptLoads == [entry])
  }

  @Test func startupImportNeverOverridesAnEntryOrChainsToAnotherModule() async throws {
    let entry = try #require(
      URL(string: "https://abs.twimg.com/x-web/x-web/entry-client-abc123.js"))
    let module = entry.deletingLastPathComponent().appendingPathComponent(
      "assets/startup-abc123.js")
    let load = #"import{x}from"./assets/startup-abc123.js";"#
    let pages = SyntheticPages(page: syntheticHomePage(scripts: [entry]))
    await pages.set(script: load + syntheticBearerScript)
    let cache = WebClientMaterialCache(pages: pages)
    _ = try await cache.material(for: owner, profile: profile())
    #expect(await pages.scriptLoads == [entry])
    await cache.discard(owner.id)
    await pages.set(script: load + syntheticBearerScript + "b=`Bearer \(syntheticBearer)X`")
    await #expect(throws: WebClientMaterialError.ambiguousBearer) {
      try await cache.material(for: owner, profile: profile())
    }
    #expect(await pages.scriptLoads == [entry, entry])
    await pages.set(script: load)
    await pages.set(module: module, source: load)
    await #expect(throws: WebClientMaterialError.missingBearer) {
      try await cache.material(for: owner, profile: profile())
    }
    #expect(await pages.scriptLoads == [entry, entry, entry, module])
    #expect(try WebClientDocument.startupScript(.main, in: load, base: syntheticScriptURL) == nil)
  }

  @Test func staticBearerRequiresMatchingDelimitersAndOneValue() throws {
    for script in ["`Bearer ${x}`", "`Bearer \(syntheticBearer)\"", "\"Bearer \(syntheticBearer)`"]
    {
      #expect(throws: WebClientMaterialError.missingBearer) {
        try WebClientDocument.bearer(in: script)
      }
    }
    #expect(throws: WebClientMaterialError.ambiguousBearer) {
      try WebClientDocument.bearer(in: syntheticBearerScript + "b=`Bearer \(syntheticBearer)X`")
    }
  }

  @Test func readsAreSharedCachedAndRefusedForAnotherUser() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let reports = Mutex<[WebClientMaterialReport]>([])
    let cache = WebClientMaterialCache(
      pages: pages, lifetime: .seconds(3600),
      report: { report in
        guard let report = report as? WebClientMaterialReport else { return }
        reports.withLock { $0.append(report) }
      })
    await pages.hold()
    let profile = try profile()
    async let first = cache.material(for: owner, profile: profile)
    async let second = cache.material(for: owner, profile: profile)
    while await pages.pageLoads == 0 { await Task.yield() }
    await pages.release()
    let (a, b) = try await (first, second)
    #expect(a.bearer == syntheticBearer && b.bearer == syntheticBearer)
    #expect(a.sessionUserID == "100001")
    #expect(await pages.pageLoads == 1)
    _ = try await cache.material(for: owner, profile: profile)
    #expect(await pages.pageLoads == 1)
    // Material is never printed with its token.
    #expect(!String(describing: a).contains("SYNTHETIC"))
    #expect(
      reports.withLock { $0 }
        == [
          WebClientMaterialReport(
            outcome: .ready, scriptFound: true, bearerLength: syntheticBearer.utf8.count,
            sessionFound: true, sessionMatchesAccount: true)
        ])

    // A new browser profile reads again; a page served for someone else is refused.
    await pages.set(page: syntheticHomePage(user: "100002"))
    await #expect(throws: WebClientMaterialError.accountMismatch) {
      try await cache.material(for: owner, profile: self.profile("SYNTHETIC-WebKit/2"))
    }
    #expect(reports.withLock { $0.last?.outcome } == .accountMismatch)
    #expect(reports.withLock { $0.last?.sessionMatchesAccount } == false)
    // Discarding the account forgets its material.
    await cache.discard(owner.id)
    await pages.set(page: syntheticHomePage(user: nil))
    let unverified = try await cache.material(for: owner, profile: profile)
    #expect(unverified.sessionUserID == nil)
    #expect(reports.withLock { $0.last?.sessionMatchesAccount } == nil)
    #expect(await pages.pageLoads == 3)
  }

  @Test func expiredMaterialIsReadAgain() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let browser = try profile()
    let origin = ContinuousClock.now
    let time = Mutex(origin)
    let cache = WebClientMaterialCache(
      pages: pages, lifetime: .milliseconds(1), now: { time.withLock { $0 } })
    _ = try await cache.material(for: owner, profile: browser)
    await pages.set(script: "no token here")
    time.withLock { $0 = origin.advanced(by: .microseconds(999)) }
    _ = try await cache.material(for: owner, profile: browser)
    #expect(await pages.scriptLoads == [syntheticScriptURL])
    time.withLock { $0 = origin.advanced(by: .milliseconds(1)) }
    await #expect(throws: WebClientMaterialError.missingBearer) {
      try await cache.material(for: owner, profile: browser)
    }
    #expect(await pages.scriptLoads == [syntheticScriptURL, syntheticScriptURL])
  }

  @Test func profileCaptureMetadataDoesNotReloadMaterial() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    for index in 0..<4 {
      let browser = try BrowserProfile(
        userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en",
        source: index.isMultiple(of: 2) ? .runtime : .fallback,
        capturedAt: Date(timeIntervalSince1970: Double(index)))
      _ = try await cache.material(for: owner, profile: browser)
    }
    #expect(await pages.pageLoads == 1)
    #expect(await pages.scriptLoads == [syntheticScriptURL])
  }

  @Test func alternatingProfilesKeepTheirMaterialWithinTheLifetime() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let browsers = [
      try profile(), try profile("SYNTHETIC-WebKit/2"),
      try BrowserProfile(userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "zh", source: .runtime),
      try BrowserProfile(
        version: 2, userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
    ]
    for _ in 0..<3 {
      for browser in browsers {
        #expect(try await cache.material(for: owner, profile: browser).sessionUserID == "100001")
      }
    }
    #expect(await pages.pageLoads == browsers.count)
    #expect(await pages.scriptLoads.count == browsers.count)
  }

  @Test func concurrentDifferentProfilesDoNotCancelEachOther() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let firstProfile = try profile()
    let otherProfile = try profile("SYNTHETIC-WebKit/2")
    await pages.hold()
    let first = Task { try await cache.material(for: owner, profile: firstProfile) }
    await pages.waitForHeldPage()
    let other = try await cache.material(for: owner, profile: otherProfile)
    await pages.release()
    #expect(try await first.value.bearer == other.bearer)
    #expect(await pages.cancelledPageLoads == 0)
    #expect(await pages.pageLoads == 2)
    _ = try await cache.material(for: owner, profile: firstProfile)
    _ = try await cache.material(for: owner, profile: otherProfile)
    #expect(await pages.pageLoads == 2)
  }

  @Test func prewarmSharesItsFlightWithTheFirstRead() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let browser = try profile()
    await pages.hold()
    await cache.prewarm(for: owner, profile: browser)
    await pages.waitForHeldPage()
    let read = Task { try await cache.material(for: owner, profile: self.profile()) }
    await cache.prewarm(for: owner, profile: browser)
    await pages.release()
    #expect(try await read.value.bearer == syntheticBearer)
    #expect(try await cache.homePage(owner: owner, profile: browser) == syntheticHomePage())
    _ = try await cache.material(for: owner, profile: profile())
    #expect(await pages.pageLoads == 1)
    #expect(await pages.scriptLoads == [syntheticScriptURL])
    #expect(await pages.cancelledPageLoads == 0)
  }

  @Test func aReadAfterFailedPrewarmStartsAFreshAttempt() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    await pages.set(failure: URLError(.notConnectedToInternet))
    let browser = try profile()
    let prewarm = try #require(await cache.prewarm(for: owner, profile: browser))
    await prewarm.value
    #expect(await pages.pageLoads == 1)
    #expect(await pages.scriptLoads.isEmpty)
    await pages.set(failure: nil)
    #expect(try await cache.material(for: owner, profile: browser).bearer == syntheticBearer)
    #expect(await pages.pageLoads == 2)
    #expect(await pages.scriptLoads == [syntheticScriptURL])
  }

  @Test func failedSharedPrewarmStillReachesAnAlreadyWaitingRead() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let browser = try profile()
    await pages.hold()
    await pages.set(failure: URLError(.notConnectedToInternet))
    let read = Task { try await cache.material(for: owner, profile: browser) }
    await pages.waitForHeldPage()
    let prewarm = try #require(await cache.prewarm(for: owner, profile: browser))
    await pages.release()
    await prewarm.value
    await #expect(throws: URLError.self) { try await read.value }
    #expect(await pages.pageLoads == 1)
    await pages.set(failure: nil)
    #expect(try await cache.material(for: owner, profile: browser).bearer == syntheticBearer)
    #expect(await pages.pageLoads == 2)
  }

  @Test func switchingAccountsReusesEachAccountsProfilesWithinTheSameGeneration() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let browser = try profile()
    let otherBrowser = try profile("SYNTHETIC-WebKit/2")
    await cache.activate(owner, profile: browser, revision: 1)
    _ = try await cache.material(for: owner, profile: browser)
    _ = try await cache.material(for: owner, profile: otherBrowser)
    let otherOwner = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
    await pages.set(page: syntheticHomePage(user: otherOwner.id.userID))
    await cache.activate(otherOwner, profile: browser, revision: 2)
    _ = try await cache.material(for: otherOwner, profile: browser)
    await cache.activate(owner, profile: browser, revision: 3)
    for profile in [browser, otherBrowser] {
      #expect(
        try await cache.material(for: owner, profile: profile).sessionUserID == owner.id.userID)
    }
    _ = try await cache.material(for: otherOwner, profile: browser)
    #expect(await pages.pageLoads == 3)
    #expect(
      await pages.scriptLoads == [syntheticScriptURL, syntheticScriptURL, syntheticScriptURL])
    #expect(await pages.cancelledPageLoads == 0)
  }

  @Test func switchingAccountsLetsThePreviousPrewarmFinish() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let browser = try profile()
    await pages.hold()
    await cache.activate(owner, profile: browser, revision: 1)
    await pages.waitForHeldPage()
    let otherOwner = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
    await pages.set(page: syntheticHomePage(user: otherOwner.id.userID))
    await cache.activate(otherOwner, profile: browser, revision: 2)
    _ = try await cache.material(for: otherOwner, profile: browser)
    await pages.release()
    #expect(try await cache.material(for: owner, profile: browser).sessionUserID == owner.id.userID)
    await cache.activate(owner, profile: browser, revision: 3)
    _ = try await cache.material(for: owner, profile: browser)
    #expect(await pages.pageLoads == 2)
    #expect(await pages.scriptLoads == [syntheticScriptURL, syntheticScriptURL])
    #expect(await pages.cancelledPageLoads == 0)
  }

  @Test func aNewSessionDiscardsOnlyThatAccountsOldProfilesAndFlight() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let browser = try profile()
    await cache.activate(owner, profile: browser, revision: 1)
    _ = try await cache.material(for: owner, profile: browser)
    let otherBrowser = try profile("SYNTHETIC-WebKit/2")
    _ = try await cache.material(for: owner, profile: otherBrowser)
    await pages.hold()
    let thirdBrowser = try profile("SYNTHETIC-WebKit/3")
    let old = Task { try await cache.material(for: owner, profile: thirdBrowser) }
    await pages.waitForHeldPage()
    let otherOwner = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
    await pages.set(page: syntheticHomePage(user: otherOwner.id.userID))
    await cache.activate(otherOwner, profile: browser, revision: 2)
    #expect(
      try await cache.material(for: otherOwner, profile: browser).sessionUserID
        == otherOwner.id.userID)
    await pages.set(page: syntheticHomePage())
    let newOwner = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    await cache.activate(newOwner, profile: browser, revision: 3)
    _ = try await cache.material(for: newOwner, profile: browser)
    await pages.release()
    await #expect(throws: WebClientMaterialError.superseded) { try await old.value }
    #expect(await pages.cancelledPageLoads == 1)
    await cache.activate(owner, profile: browser, revision: 1)
    _ = try await cache.material(for: otherOwner, profile: browser)
    _ = try await cache.material(for: newOwner, profile: browser)
    #expect(await pages.pageLoads == 5)
    for profile in [browser, otherBrowser, thirdBrowser] {
      _ = try await cache.material(for: owner, profile: profile)
    }
    #expect(await pages.pageLoads == 8)
  }

  @Test func discardedFlightCannotReturnAReplacementEntry() async throws {
    let pages = SyntheticPages(page: syntheticHomePage())
    let cache = WebClientMaterialCache(pages: pages)
    let browser = try profile()
    await pages.hold()
    let old = Task { try await cache.material(for: owner, profile: browser) }
    await pages.waitForHeldPage()
    await cache.discard(owner.id)
    _ = try await cache.material(for: owner, profile: browser)
    await pages.release()
    await #expect(throws: WebClientMaterialError.superseded) { try await old.value }
    #expect(await pages.pageLoads == 2)
  }

  /// Synthetic home pages modelled on the 2026-09-26 observation: the enablement fixtures of
  /// X-WEB-03 (the real page carries the session's own state, so it is never stored).
  @Test(arguments: ["home-signed-in", "home-without-session", "home-two-main-scripts"])
  func syntheticHomePagesYieldTheirExpectedMaterial(name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/X-WEB-03")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "synthetic")
    let document = try #require(fixture.at(["payload", "document"])?.stringValue)
    let expected = try #require(fixture.at(["payload", "expected"]))
    #expect(WebClientDocument.sessionUserID(in: document) == expected.at(["session"])?.stringValue)
    if let script = expected.at(["script"])?.stringValue {
      #expect(try WebClientDocument.mainScript(in: document).absoluteString == script)
      let source = try #require(fixture.at(["payload", "mainScript"])?.stringValue)
      let bearer = try WebClientDocument.bearer(in: source)
      #expect(Int64(bearer.utf8.count) == expected.at(["bearerLength"])?.integerValue)
    } else {
      #expect(throws: WebClientMaterialError.ambiguousScript) {
        try WebClientDocument.mainScript(in: document)
      }
    }
  }

}

#if DEBUG
  extension WebClientMaterialTests {
    @Test(.timeLimit(.minutes(1)))
    func cancelledWaiterLeavesSharedReadBeforeReleaseWhileAnotherWindowGetsResult() async throws {
      let gate = SharedReadCancellationGate()
      defer { gate.release() }
      let pages = HeldPages(page: syntheticHomePage(), gates: [1: gate])
      let cache = WebClientMaterialCache(pages: pages)
      let browser = try profile()
      var entered = pages.entered.makeAsyncIterator()
      var stats = await cache.debugFlightObservations().makeAsyncIterator()
      let cancelledWindow = Task { try await cache.material(for: owner, profile: browser) }
      #expect(await entered.next() == 1)
      let activeWindow = Task { try await cache.homePage(owner: owner, profile: browser) }
      while let current = await stats.next() {
        if current == .init(flights: 1, waiters: 2) { break }
      }
      cancelledWindow.cancel()
      await #expect(throws: CancellationError.self) { try await cancelledWindow.value }
      #expect(await cache.debugFlightStatistics == .init(flights: 1, waiters: 1))
      #expect(gate.cancellationSignals == 0)
      gate.release()
      #expect(try await activeWindow.value == syntheticHomePage())
      #expect(try await cache.material(for: owner, profile: browser).bearer == syntheticBearer)
      #expect(await pages.pageLoads == 1)
      #expect(await pages.scriptLoads == [syntheticScriptURL])
      #expect(gate.cancellationSignals == 0)
      #expect(await cache.debugFlightStatistics == .init(flights: 0, waiters: 0))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledWaiterDoesNotCancelSharedPrewarmAndCachesResult() async throws {
      let gate = SharedReadCancellationGate()
      defer { gate.release() }
      let pages = HeldPages(page: syntheticHomePage(), gates: [1: gate])
      let cache = WebClientMaterialCache(pages: pages)
      let browser = try profile()
      var entered = pages.entered.makeAsyncIterator()
      var stats = await cache.debugFlightObservations().makeAsyncIterator()
      let prewarm = try #require(await cache.prewarm(for: owner, profile: browser))
      #expect(await entered.next() == 1)
      let read = Task { try await cache.material(for: owner, profile: browser) }
      while let current = await stats.next() {
        if current == .init(flights: 1, waiters: 2) { break }
      }
      read.cancel()
      await #expect(throws: CancellationError.self) { try await read.value }
      #expect(await cache.debugFlightStatistics == .init(flights: 1, waiters: 1))
      #expect(gate.cancellationSignals == 0)
      gate.release()
      await prewarm.value
      #expect(try await cache.material(for: owner, profile: browser).bearer == syntheticBearer)
      #expect(await pages.pageLoads == 1)
      #expect(await pages.scriptLoads == [syntheticScriptURL])
      #expect(gate.cancellationSignals == 0)
    }

    /// Cancelling the only holder of a flight, a read or a standalone prewarm, cancels the flight
    /// before its release, and a later read recovers with one new load.
    @Test(.timeLimit(.minutes(1)), arguments: ["read", "prewarm"])
    func cancellingSoleHolderCancelsFlightBeforeReleaseAndAllowsRecovery(holder: String)
      async throws
    {
      let gate = SharedReadCancellationGate()
      defer { gate.release() }
      let pages = HeldPages(page: syntheticHomePage(), gates: [1: gate])
      let cache = WebClientMaterialCache(pages: pages)
      let browser = try profile()
      var entered = pages.entered.makeAsyncIterator()
      var cancelled = gate.cancelledStream.makeAsyncIterator()
      if holder == "read" {
        let sole = Task { try await cache.material(for: owner, profile: browser) }
        #expect(await entered.next() == 1)
        sole.cancel()
        await #expect(throws: CancellationError.self) { try await sole.value }
      } else {
        let prewarm = try #require(await cache.prewarm(for: owner, profile: browser))
        #expect(await entered.next() == 1)
        prewarm.cancel()
        await prewarm.value
      }
      #expect(await cancelled.next() != nil)
      #expect(await cache.debugFlightStatistics == .init(flights: 0, waiters: 0))
      #expect(try await cache.material(for: owner, profile: browser).bearer == syntheticBearer)
      #expect(await pages.pageLoads == 2)
      gate.release()
      #expect(try await cache.material(for: owner, profile: browser).bearer == syntheticBearer)
      #expect(await pages.pageLoads == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingWaiterOnDiscardedFlightExitsBeforeReleaseWhileReplacementSucceeds() async throws
    {
      let gate = SharedReadCancellationGate()
      defer { gate.release() }
      let pages = HeldPages(page: syntheticHomePage(), gates: [1: gate])
      let cache = WebClientMaterialCache(pages: pages)
      let browser = try profile()
      var entered = pages.entered.makeAsyncIterator()
      var cancelled = gate.cancelledStream.makeAsyncIterator()
      let discarded = Task { try await cache.material(for: owner, profile: browser) }
      #expect(await entered.next() == 1)
      await cache.discard(owner.id)
      #expect(await cancelled.next() != nil)
      discarded.cancel()
      await #expect(throws: CancellationError.self) { try await discarded.value }
      let replacement = try await cache.material(for: owner, profile: browser)
      #expect(replacement.bearer == syntheticBearer)
      #expect(await pages.pageLoads == 2)
      gate.release()
      #expect(await cache.debugFlightStatistics == .init(flights: 0, waiters: 0))
    }
  }
#endif
