import Foundation
public import RoostDomain
public import RoostIdentity

extension PostMediaWarning {
  /// The wrapper carries only the observed media visibility object. Any other interstitial or
  /// restriction keeps the whole post limited.
  public static func onlyMediaVisibility(_ wrapper: JSONValue) -> Bool {
    wrapper.objectValue?.keys.allSatisfy {
      ["__typename", "tweet", "mediaVisibilityResults"].contains($0)
    } == true
  }

  /// `mediaVisibilityResults.blurred_image_interstitial` with a nonempty title or body. The
  /// observed object is `{opacity, text: {text}, title: {text}}`; unknown extra fields do not
  /// hide a known interstitial, but no known text means no confirmed warning.
  public static func decode(_ visibility: JSONValue?) -> PostMediaWarning? {
    guard let visibility, let object = visibility.objectValue,
      let interstitial = object["blurred_image_interstitial"],
      interstitial.objectValue != nil
    else { return nil }
    let title = normalized(interstitial.at(["title", "text"])?.stringValue)
    let text = normalized(interstitial.at(["text", "text"])?.stringValue)
    guard title != nil || text != nil else { return nil }
    return PostMediaWarning(title: title, text: text)
  }

  private static func normalized(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 4096 else { return nil }
    return trimmed
  }
}
