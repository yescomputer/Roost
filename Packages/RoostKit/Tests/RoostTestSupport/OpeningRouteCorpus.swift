public import Foundation
public import RoostDomain
import RoostIdentity

public struct OpeningRouteExpectation: Codable, Sendable, Equatable {
  public struct ResolutionSpec: Codable, Sendable, Equatable {
    public let kind: String
    public let tab: String?
    public let id: String?
    public let username: String?
    public let index: Int?
    public let query: String?
    public let filter: String?
  }

  public let url: String
  public let openingLink: String?
  public let actionAcceptedDeeplink: Bool
  public let resolution: ResolutionSpec

  public func expectedResolution(for parsedURL: URL) throws -> LinkResolution {
    switch resolution.kind {
    case "tab":
      guard let raw = resolution.tab, let tab = AppTab(rawValue: raw) else {
        throw CocoaError(.coderInvalidValue)
      }
      return .tab(tab)
    case "search":
      guard let query = resolution.query else { throw CocoaError(.coderInvalidValue) }
      return .route(.search(query: query, filter: resolution.filter))
    case "post":
      guard let id = resolution.id else { throw CocoaError(.coderInvalidValue) }
      return .route(.post(PostIdentity(postID: id)))
    case "postPhoto":
      guard let id = resolution.id, let index = resolution.index else {
        throw CocoaError(.coderInvalidValue)
      }
      return .route(.post(PostIdentity(postID: id), media: .photo(index)))
    case "postVideo":
      guard let id = resolution.id, let index = resolution.index else {
        throw CocoaError(.coderInvalidValue)
      }
      return .route(.post(PostIdentity(postID: id), media: .video(index)))
    case "userName":
      guard let username = resolution.username else { throw CocoaError(.coderInvalidValue) }
      return .route(.user(.username(username)))
    case "userID":
      guard let id = resolution.id else { throw CocoaError(.coderInvalidValue) }
      return .route(.user(.id(UserIdentity(userID: id))))
    case "list":
      guard let id = resolution.id else { throw CocoaError(.coderInvalidValue) }
      return .route(.list(id))
    case "community":
      guard let id = resolution.id else { throw CocoaError(.coderInvalidValue) }
      return .route(.community(id))
    case "messages":
      return .route(.messages)
    case "settings":
      return .route(.settings)
    case "conversation":
      guard let id = resolution.id else { throw CocoaError(.coderInvalidValue) }
      return .route(.conversation(id))
    case "space":
      guard let id = resolution.id else { throw CocoaError(.coderInvalidValue) }
      return .route(.space(id))
    case "broadcast":
      guard let id = resolution.id else { throw CocoaError(.coderInvalidValue) }
      return .route(.broadcast(id))
    case "externalWeb":
      return .externalWeb(parsedURL)
    case "unsupported":
      return .unsupported
    default:
      throw CocoaError(.coderInvalidValue)
    }
  }
}

private final class OpeningRouteBundleToken {}

public enum OpeningRouteCorpus {
  public static func load() throws -> [OpeningRouteExpectation] {
    #if SWIFT_PACKAGE
      let bundle = Bundle.module
    #else
      let bundle = Bundle(for: OpeningRouteBundleToken.self)
    #endif
    guard
      let url = bundle.url(
        forResource: "opening-routes", withExtension: "json", subdirectory: "Fixtures")
        ?? bundle.url(forResource: "opening-routes", withExtension: "json")
    else {
      throw CocoaError(.fileNoSuchFile)
    }
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode([OpeningRouteExpectation].self, from: data)
  }
}
