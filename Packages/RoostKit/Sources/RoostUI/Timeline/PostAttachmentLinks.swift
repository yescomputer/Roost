import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostText

/// The links in a post's text that stand for something the post already shows under it: its
/// link card, its Article or the post it quotes. As on X, such a link is left out where it ends
/// the text, so the card is not announced twice; the same link mid-text stays.
nonisolated enum PostAttachmentLinks {
  static func document(_ document: TextDocument, post: PostRecord) -> TextDocument {
    let card = post.card?.url.absoluteString
    let article = post.articlePreview?.id
    let quoted = post.quote?.identity?.postID
    guard card != nil || article != nil || quoted != nil else { return document }
    return document.associatingLinks { entity in
      if let card, entity.rawURL == card || entity.expandedURL == card { return true }
      guard let expanded = SafeTextURL.parse(entity.expandedURL) else { return false }
      if let article, articleID(expanded) == article { return true }
      if let quoted, case .post(let id, _)? = LinkGrammar.parseWeb(expanded), id == quoted {
        return true
      }
      return false
    }
  }

  /// The Article an X link opens (`x.com/i/article/<id>`, or under the author's name).
  static func articleID(_ url: URL) -> String? {
    guard let host = url.host(percentEncoded: false)?.lowercased(),
      ["x.com", "twitter.com"].contains(
        host.hasPrefix("www.") || host.hasPrefix("mobile.")
          ? String(host.drop { $0 != "." }.dropFirst()) : host)
    else { return nil }
    let path = url.pathComponents.filter { $0 != "/" }
    guard path.count == 3, path[1] == "article" || path[1] == "articles", !path[2].isEmpty
    else { return nil }
    return path[2]
  }
}
