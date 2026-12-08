import Foundation
import Testing

@testable import RoostAppleBridges
@testable import RoostPlatform

struct WebAuthenticationNavigationTests {
  @Test func anInitialOpaqueSourceDoesNotBlockTheLoginDestination() throws {
    let policy = WebAuthenticationNavigation()
    let login = try #require(URL(string: "https://x.com/i/flow/login"))
    let blank = try #require(URL(string: "about:blank"))
    let trustedSource = policy.trusts(scheme: "", host: "", port: 0)
    #expect(!trustedSource)
    #expect(policy.allows(login, mainFrame: true, trustedBlank: trustedSource))
    #expect(!policy.allows(blank, mainFrame: true, trustedBlank: trustedSource))
    #expect(!policy.allowsPopup(login, scheme: "", host: "", port: 0))
    #expect(!policy.allowsPopup(blank, scheme: "", host: "", port: 0))
  }

  @Test(arguments: [
    "", " ", "https:", "https://", "1https", "https\n", "\0", "💥", "http", "about", "file",
    "data", "javascript",
  ])
  func invalidOrNonHTTPSOriginsAreUntrusted(scheme: String) throws {
    let blank = try #require(URL(string: "about:blank"))
    let login = WebAuthenticationNavigation()
    let challenge = WebAuthenticationNavigation(challenge: URL(string: "https://x.com/")!)
    for policy in [login, challenge] {
      #expect(!policy.trusts(scheme: scheme, host: "x.com", port: 443))
      #expect(!policy.allowsPopup(blank, scheme: scheme, host: "x.com", port: 443))
    }
  }

  @Test(arguments: [Int.min, -1, 65_536, Int.max])
  func invalidOriginPortsAreUntrusted(port: Int) {
    let policy = WebAuthenticationNavigation()
    #expect(!policy.trusts(scheme: "https", host: "x.com", port: port))
  }

  @Test func secureOriginsKeepDefaultPortsAndHostBoundaries() throws {
    let policy = WebAuthenticationNavigation()
    for port in [0, 443] {
      #expect(policy.trusts(scheme: "https", host: "x.com", port: port))
      #expect(policy.trusts(scheme: "HTTPS", host: "ACCOUNTS.GOOGLE.COM", port: port))
      #expect(!policy.trusts(scheme: "https", host: "", port: port))
      #expect(!policy.trusts(scheme: "https", host: "x.com.other.invalid", port: port))
    }
    #expect(!policy.trusts(scheme: "https", host: "x.com", port: 8443))
    let challenge = WebAuthenticationNavigation(
      challenge: try #require(URL(string: "https://127.0.0.1:9443/challenge")))
    #expect(challenge.trusts(scheme: "https", host: "127.0.0.1", port: 9443))
    #expect(!challenge.trusts(scheme: "https", host: "127.0.0.1", port: 0))
  }

  @Test(arguments: [
    "https://x.com/i/flow/login", "https://api.x.com/", "https://mobile.twitter.com/",
    "https://accounts.google.com/", "https://appleid.apple.com/", "https://x.com:443/home",
  ])
  func loginMainDocumentsRemainWithinAuthenticationProviders(address: String) throws {
    let policy = WebAuthenticationNavigation()
    let url = try #require(URL(string: address))
    #expect(policy.allows(url, mainFrame: true))
    #expect(policy.allowsPopup(url, scheme: "https", host: "x.com", port: 0))
  }

  @Test(arguments: [
    "https://other.invalid/", "https://x.com.other.invalid/", "https://notx.com/",
    "https://evil.accounts.google.com/", "https://appleid.apple.com.other.invalid/",
    "https://x.com:8443/", "http://x.com/", "https://user:password@x.com/",
    "https://127.0.0.1:9443/login", "about:config", "data:text/html,hi", "javascript:alert(1)",
  ])
  func foreignMainDocumentsAndDowngradesAreRejected(address: String) throws {
    let url = try #require(URL(string: address))
    let policy = WebAuthenticationNavigation()
    #expect(!policy.allows(url, mainFrame: true))
    #expect(!policy.allowsPopup(url, scheme: "https", host: "x.com", port: 443))
    #expect(WebAuthenticationNavigation.reportsRejection(url, shownPage: false))
  }

  @Test func secureCaptchaFramesCannotBecomeTrustedBlankPopups() throws {
    let policy = WebAuthenticationNavigation()
    let frame = try #require(URL(string: "https://captcha.invalid/frame"))
    let blank = try #require(URL(string: "about:blank"))
    let x = try #require(URL(string: "https://x.com/home"))
    #expect(policy.allows(frame, mainFrame: false))
    #expect(policy.allows(blank, mainFrame: false))
    #expect(!policy.allows(blank, mainFrame: true))
    #expect(policy.allows(blank, mainFrame: true, trustedBlank: true))
    #expect(policy.allowsPopup(blank, scheme: "https", host: "accounts.google.com", port: 443))
    for url in [blank, x, frame] {
      #expect(!policy.allowsPopup(url, scheme: "https", host: "captcha.invalid", port: 443))
      #expect(!policy.allowsPopup(url, scheme: "http", host: "x.com", port: 80))
    }
    let custom = try #require(URL(string: "twitter://home"))
    #expect(!policy.allows(custom, mainFrame: true))
    #expect(!WebAuthenticationNavigation.reportsRejection(custom, shownPage: true))
    #expect(WebAuthenticationNavigation.reportsRejection(frame, shownPage: true))
    #expect(
      WebAuthenticationNavigation.reportsRejection(URL(string: "http://x.com")!, shownPage: true))
  }

  @Test func inlineChallengeDocumentsStayInsideSubframes() throws {
    let srcdoc = try #require(URL(string: "about:srcdoc"))
    let policies = [
      WebAuthenticationNavigation(),
      WebAuthenticationNavigation(challenge: try #require(URL(string: "https://x.com/"))),
    ]
    for policy in policies {
      #expect(policy.allows(srcdoc, mainFrame: false))
      #expect(!policy.allows(srcdoc, mainFrame: true))
      #expect(!policy.allows(srcdoc, mainFrame: true, trustedBlank: true))
      #expect(!policy.allowsPopup(srcdoc, scheme: "https", host: "x.com", port: 443))
      #expect(
        !policy.allowsPopup(
          srcdoc, scheme: "https", host: "challenges.cloudflare.com", port: 443))
      for address in [
        "about:srcdoc?next=https://other.invalid", "about:srcdoc/", "about:config",
        "data:text/html,hi", "javascript:alert(1)", "file:///tmp/probe.html",
      ] {
        #expect(!policy.allows(try #require(URL(string: address)), mainFrame: false))
      }
    }
  }

  @Test(arguments: [
    "https://x.com/", "https://api.x.com/", "https://upload.x.com/",
    "https://127.0.0.1:9443/challenge",
  ])
  func challengeMainDocumentsStayOnTheirCapturedOrigin(address: String) throws {
    let page = try #require(URL(string: address))
    let policy = WebAuthenticationNavigation(challenge: page)
    #expect(policy.allows(page.appendingPathComponent("home"), mainFrame: true))
    for address in [
      "https://other.invalid", "http://x.com", "https://x.com:8443", "https://accounts.google.com",
    ] {
      #expect(!policy.allows(try #require(URL(string: address)), mainFrame: true))
    }
    #expect(policy.allows(URL(string: "https://captcha.invalid")!, mainFrame: false))
  }

  #if DEBUG
    @Test func loopbackLoginExceptionIsExplicitAndPortBound() throws {
      let ordinary = WebAuthenticationNavigation()
      let validation = WebAuthenticationNavigation(loginValidationPort: 9443)
      let allowed = try #require(URL(string: "https://127.0.0.1:9443/login"))
      #expect(!ordinary.allows(allowed, mainFrame: true))
      #expect(validation.allows(allowed, mainFrame: true))
      for address in [
        "http://127.0.0.1:9443/login", "https://127.0.0.1:9444/login",
        "https://localhost:9443/login",
      ] {
        #expect(!validation.allows(try #require(URL(string: address)), mainFrame: true))
      }
    }
  #endif

  @Test func navigationFailuresIgnoreOnlyTheKnownCancellationDomains() {
    #expect(WebNavigationFailure.classify(URLError(.cancelled)) == .ignore)
    #expect(
      WebNavigationFailure.classify(NSError(domain: "WebKitErrorDomain", code: 102)) == .ignore)
    #expect(WebNavigationFailure.classify(NSError(domain: "other", code: 102)) == .connection)
    #expect(
      WebNavigationFailure.classify(NSError(domain: "other", code: NSURLErrorCancelled))
        == .connection)
    for code in [
      NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
      NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
      NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
      NSURLErrorClientCertificateRequired,
    ] {
      #expect(WebNavigationFailure.classify(NSError(domain: NSURLErrorDomain, code: code)) == .tls)
      #expect(WebNavigationFailure.classify(NSError(domain: "other", code: code)) == .connection)
    }
  }
}

struct HLSDurationToleranceTests {
  /// Rounded `#EXTINF` sums and passthrough edits move a valid copy by more than half a second;
  /// only a clearly different length is refused.
  @Test func passthroughCopiesWithinTheSanityBoundAreKept() {
    #expect(HLSVideoExport.durationMatches(31.9, expected: 30))
    #expect(HLSVideoExport.durationMatches(117, expected: 120))
    #expect(!HLSVideoExport.durationMatches(25, expected: 30))
    #expect(!HLSVideoExport.durationMatches(100, expected: 120))
    #expect(!HLSVideoExport.durationMatches(.nan, expected: 30))
    #expect(!HLSVideoExport.durationMatches(30, expected: 0))
  }
}
