public import Foundation
public import RoostDomain
public import RoostNetworking

/// Checks GitHub Releases for a newer version of Roost without account credentials or redirects.
public struct GitHubReleaseChecker: AppUpdateChecking {
  public static let api = URL(string: "https://api.github.com")!
  static let maximumResponseBytes = 256 * 1024

  private let transport: any HTTPTransport
  private let owner: String
  private let repository: String

  public init(
    transport: any HTTPTransport,
    owner: String = AppUpdateMetadata.repositoryOwner,
    repository: String = AppUpdateMetadata.repositoryName
  ) {
    self.transport = transport
    self.owner = owner
    self.repository = repository
  }

  private struct ReleasePayload: Decodable {
    let tagName: String
    let htmlURL: String
    let name: String?
    let draft: Bool?
    let prerelease: Bool?

    enum CodingKeys: String, CodingKey {
      case tagName = "tag_name"
      case htmlURL = "html_url"
      case name
      case draft
      case prerelease
    }
  }

  @concurrent
  public func checkForUpdate(currentVersion: String) async -> AppUpdateCheckOutcome {
    guard let installed = AppVersion(currentVersion),
      let url = URL(
        string: "\(Self.api.absoluteString)/repos/\(owner)/\(repository)/releases/latest")
    else {
      return .failed(.unexpectedResponse)
    }

    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

    let response: NetworkResponse
    do {
      response = try await transport.send(
        request, maximumBytes: Self.maximumResponseBytes, priority: .normal)
    } catch is CancellationError {
      return .failed(.cancelled)
    } catch TransportError.responseTooLarge {
      return .failed(.unexpectedResponse)
    } catch let error as URLError where error.code == .cancelled {
      return .failed(.cancelled)
    } catch {
      return .failed(.network)
    }

    switch response.status {
    case 200 where response.url == url:
      break
    case 404:
      return .failed(.noRelease)
    case 429:
      return .failed(.rateLimited)
    case 403
    where response.headers["x-ratelimit-remaining"] == "0"
      || response.headers["retry-after"] != nil:
      return .failed(.rateLimited)
    default:
      return .failed(.unexpectedResponse)
    }

    guard let payload = try? JSONDecoder().decode(ReleasePayload.self, from: response.body) else {
      return .failed(.unexpectedResponse)
    }
    if payload.draft == true || payload.prerelease == true {
      return .failed(.noRelease)
    }
    guard let latest = AppVersion(payload.tagName),
      let releaseURL = validatedReleaseURL(payload.htmlURL)
    else {
      return .failed(.unexpectedResponse)
    }
    if latest > installed {
      let cleanedTitle = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)
      let info = AppReleaseInfo(
        version: latest,
        tagName: payload.tagName.trimmingCharacters(in: .whitespacesAndNewlines),
        releaseURL: releaseURL,
        title: cleanedTitle?.isEmpty == true ? nil : cleanedTitle)
      return .updateAvailable(info)
    }
    return .upToDate(currentVersion: installed.raw)
  }

  private func validatedReleaseURL(_ raw: String) -> URL? {
    guard let components = URLComponents(string: raw),
      components.scheme?.lowercased() == "https",
      components.host?.lowercased() == "github.com",
      components.user == nil,
      components.password == nil,
      components.port == nil
    else { return nil }
    let expectedPrefix = "/\(owner)/\(repository)/".lowercased()
    guard components.path.lowercased().hasPrefix(expectedPrefix) else { return nil }
    return components.url
  }
}
