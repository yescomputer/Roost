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

  /// One answer to the latest-release request and the outcome it must map to.
  struct ReleaseAnswer: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var status = 200
    var body = ""
    var headers: [String: String] = [:]
    /// The URL the answer came from when a redirect replaced the request's own.
    var answeredFrom: URL?
    var offline = false
    let expected: AppUpdateCheckOutcome

    static func release(_ tag: String, htmlURL: String? = nil, extra: String = "") -> String {
      let url = htmlURL ?? "https://github.com/yescomputer/Roost/releases/tag/\(tag)"
      return #"{"tag_name":"\#(tag)","html_url":"\#(url)"\#(extra)}"#
    }
  }

  @Test(arguments: [
    ReleaseAnswer(
      testDescription: "same version with v prefix",
      body: ReleaseAnswer.release("v1.0.0", extra: #","draft":false,"prerelease":false"#),
      expected: .upToDate(currentVersion: "1.0")),
    ReleaseAnswer(
      testDescription: "same version",
      body: ReleaseAnswer.release("1.0", extra: #","draft":false,"prerelease":false"#),
      expected: .upToDate(currentVersion: "1.0")),
    ReleaseAnswer(
      testDescription: "older version",
      body: ReleaseAnswer.release("v0.9.5", extra: #","draft":false,"prerelease":false"#),
      expected: .upToDate(currentVersion: "1.0")),
    ReleaseAnswer(
      testDescription: "untrusted host",
      body: ReleaseAnswer.release(
        "v2.0.0", htmlURL: "https://evil.example/yescomputer/Roost/releases/tag/v2.0.0"),
      expected: .failed(.unexpectedResponse)),
    ReleaseAnswer(
      testDescription: "other repository",
      body: ReleaseAnswer.release(
        "v2.0.0", htmlURL: "https://github.com/other/repo/releases/tag/v2.0.0"),
      expected: .failed(.unexpectedResponse)),
    ReleaseAnswer(
      testDescription: "redirected",
      body: ReleaseAnswer.release("v2.0.0"),
      answeredFrom: URL(string: "https://api.github.com/repos/other/Roost/releases/latest")!,
      expected: .failed(.unexpectedResponse)),
    ReleaseAnswer(
      testDescription: "draft",
      body: ReleaseAnswer.release("v2.0.0", extra: #","draft":true"#),
      expected: .failed(.noRelease)),
    ReleaseAnswer(testDescription: "404", status: 404, expected: .failed(.noRelease)),
    ReleaseAnswer(
      testDescription: "rate limited", status: 403, headers: ["x-ratelimit-remaining": "0"],
      expected: .failed(.rateLimited)),
    ReleaseAnswer(testDescription: "offline", offline: true, expected: .failed(.network)),
  ])
  func answerMapsToItsOutcome(_ answer: ReleaseAnswer) async {
    let transport = makeReleaseTransport { request in
      if answer.offline { throw URLError(.notConnectedToInternet) }
      return NetworkResponse(
        url: answer.answeredFrom ?? request.url!, status: answer.status, headers: answer.headers,
        body: Data(answer.body.utf8))
    }
    #expect(
      await GitHubReleaseChecker(transport: transport).checkForUpdate(currentVersion: "1.0")
        == answer.expected)
  }
}
