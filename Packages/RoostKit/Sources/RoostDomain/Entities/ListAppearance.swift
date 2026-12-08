public import Foundation

public enum ListBanner: Sendable, Equatable, Codable {
  case custom(mediaID: String, url: URL)
  case defaultImage(URL)
}

public struct ListAppearance: Sendable, Equatable, Codable {
  public let list: ListSummary
  public let muting: Bool?
  public let banner: ListBanner?
  public init(list: ListSummary, muting: Bool?, banner: ListBanner?) {
    self.list = list
    self.muting = muting
    self.banner = banner
  }
}
