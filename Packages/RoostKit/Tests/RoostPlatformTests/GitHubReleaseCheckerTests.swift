import Foundation
import RoostDomain
import RoostLive
import RoostNetworking
import RoostTestSupport
import Testing

private func makeReleaseTransport(
  _ handler: @escaping @Sendable (URLRequest) throws -> NetworkResponse
) -> StubHTTPTransport {
  StubHTTPTransport { request, maximumBytes in
    let response = try handler(request)
    if response.body.count > maximumBytes {
      throw TransportError.responseTooLarge
    }
    return response
  }
}

struct GitHubReleaseCheckerTests {
  private static let releaseURL = URL(
    string: "https://api.github.com/repos/yescomputer/Roost/releases/latest")!

  @Test func returnsUpdateAvailableWhenRemoteVersionIsNewer() async throws {
    let payload = Data(
      #"{"tag_name":"v1.2.0","html_url":"https://github.com/yescomputer/Roost/releases/tag/v1.2.0","name":"Roost 1.2.0","draft":false,"prerelease":false}"#
        .utf8)
    let transport = makeReleaseTransport { request in
      NetworkResponse(url: request.url!, status: 200, body: payload)
    }
    let checker = GitHubReleaseChecker(transport: transport)
    let outcome = await checker.checkForUpdate(currentVersion: "1.0")
    let request = try #require(await transport.sent.last)
    #expect(request.url == Self.releaseURL)
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)

    guard case .updateAvailable(let info) = outcome else {
      Issue.record("Expected updateAvailable, got \(outcome)")
      return
    }
    #expect(info.version == AppVersion("1.2.0"))
    #expect(info.tagName == "v1.2.0")
    #expect(
      info.releaseURL.absoluteString
        == "https://github.com/yescomputer/Roost/releases/tag/v1.2.0")
    #expect(info.title == "Roost 1.2.0")
  }

  @Test func returnsUpToDateWhenRemoteVersionMatchesOrIsOlder() async {
    for tag in ["v1.0.0", "1.0", "v0.9.5"] {
      let payload = Data(
        #"{"tag_name":"\#(tag)","html_url":"https://github.com/yescomputer/Roost/releases/tag/\#(tag)","draft":false,"prerelease":false}"#
          .utf8)
      let transport = makeReleaseTransport { request in
        NetworkResponse(url: request.url!, status: 200, body: payload)
      }
      let checker = GitHubReleaseChecker(transport: transport)
      let outcome = await checker.checkForUpdate(currentVersion: "1.0")
      #expect(outcome == .upToDate(currentVersion: "1.0"))
    }
  }

  @Test func rejectsUntrustedReleaseURLRedirectAndDrafts() async {
    let untrustedHost = Data(
      #"{"tag_name":"v2.0.0","html_url":"https://evil.example/yescomputer/Roost/releases/tag/v2.0.0"}"#
        .utf8)
    let wrongRepo = Data(
      #"{"tag_name":"v2.0.0","html_url":"https://github.com/other/repo/releases/tag/v2.0.0"}"#
        .utf8)
    for body in [untrustedHost, wrongRepo] {
      let transport = makeReleaseTransport { request in
        NetworkResponse(url: request.url!, status: 200, body: body)
      }
      let checker = GitHubReleaseChecker(transport: transport)
      #expect(await checker.checkForUpdate(currentVersion: "1.0") == .failed(.unexpectedResponse))
    }

    let redirected = makeReleaseTransport { _ in
      let body = Data(
        #"{"tag_name":"v2.0.0","html_url":"https://github.com/yescomputer/Roost/releases/tag/v2.0.0"}"#
          .utf8)
      return NetworkResponse(
        url: URL(string: "https://api.github.com/repos/other/Roost/releases/latest")!, status: 200,
        body: body)
    }
    #expect(
      await GitHubReleaseChecker(transport: redirected).checkForUpdate(currentVersion: "1.0")
        == .failed(.unexpectedResponse))

    let draftPayload = Data(
      #"{"tag_name":"v2.0.0","html_url":"https://github.com/yescomputer/Roost/releases/tag/v2.0.0","draft":true}"#
        .utf8)
    let draftTransport = makeReleaseTransport { request in
      NetworkResponse(url: request.url!, status: 200, body: draftPayload)
    }
    #expect(
      await GitHubReleaseChecker(transport: draftTransport).checkForUpdate(currentVersion: "1.0")
        == .failed(.noRelease))
  }

  @Test func mapsHTTPErrorsAndNetworkFailures() async {
    let notFound = makeReleaseTransport { request in
      NetworkResponse(url: request.url!, status: 404)
    }
    #expect(
      await GitHubReleaseChecker(transport: notFound).checkForUpdate(currentVersion: "1.0")
        == .failed(.noRelease))

    let rateLimited = makeReleaseTransport { request in
      NetworkResponse(
        url: request.url!, status: 403, headers: ["x-ratelimit-remaining": "0"])
    }
    #expect(
      await GitHubReleaseChecker(transport: rateLimited).checkForUpdate(currentVersion: "1.0")
        == .failed(.rateLimited))

    let offline = makeReleaseTransport { _ in
      throw URLError(.notConnectedToInternet)
    }
    #expect(
      await GitHubReleaseChecker(transport: offline).checkForUpdate(currentVersion: "1.0")
        == .failed(.network))
  }
}
