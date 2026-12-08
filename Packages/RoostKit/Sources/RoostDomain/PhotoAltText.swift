import Foundation

/// Photo descriptions use a separate budget from the post. UTF-16 units match the web
/// editor's textarea limit, including surrogate pairs, rather than weighted tweet length.
public enum PhotoAltText {
  public static let maximumLength = 1_000

  public static func supports(_ contentType: String?) -> Bool {
    ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(contentType ?? "")
  }

  public static func normalized(_ text: String?) -> String? {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return text
  }

  public static func remaining(_ text: String?) -> Int {
    maximumLength - (text?.utf16.count ?? 0)
  }
}
