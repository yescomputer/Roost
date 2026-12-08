import Foundation
public import RoostDomain
public import RoostIdentity

extension ListAppearance {
  public static func decode(_ data: JSONValue, owner: AccountID, listID: String) throws -> Self {
    let list = try ListManagementProtocol.list(
      data, path: ["list"], owner: owner, requestedID: listID)
    let raw = data.at(["list"])
    let custom = raw?.at(["custom_banner_media_results", "result"])
    func image(_ value: JSONValue?) -> URL? {
      guard let text = value?.at(["media_info", "original_img_url"])?.stringValue,
        let url = URL(string: text), url.scheme == "https", url.host == "pbs.twimg.com",
        url.user == nil, url.password == nil, url.port == nil
      else { return nil }
      return url
    }
    let banner: ListBanner?
    if let id = custom?.at(["media_id"])?.stringValue, !id.isEmpty, let url = image(custom) {
      banner = .custom(mediaID: id, url: url)
    } else if raw?.at(["custom_banner_media"]) == nil,
      raw?.at(["custom_banner_media_results"]) == nil,
      let url = image(raw?.at(["default_banner_media"])),
      raw?.at(["member_count"])?.integerValue != nil
    {
      banner = .defaultImage(url)
    } else {
      banner = nil
    }
    return Self(list: list, muting: raw?.at(["muting"])?.boolValue, banner: banner)
  }
}
