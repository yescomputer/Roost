import Foundation
public import RoostDomain
import RoostText

/// Block IDs are local to an article. Including the article prevents repeated headings
/// or another article in a quote from sharing a scroll destination.
public nonisolated enum ArticleScrollTarget: Sendable, Hashable {
  case beginning(article: String)
  case block(article: String, block: String)
}

public nonisolated struct ArticleOutline: Sendable, Equatable {
  public nonisolated struct Heading: Sendable, Equatable, Identifiable {
    public let id: ArticleScrollTarget
    public let blockID: String
    public let title: String
    public let level: Int
  }
  public let headings: [Heading]
  public init(_ article: ArticlePreview) {
    var seen: Set<String> = []
    headings = (article.body?.blocks ?? []).compactMap { block in
      let title = block.text.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard block.kind == .heading, !title.isEmpty, seen.insert(block.id).inserted else {
        return nil
      }
      return Heading(
        id: .block(article: article.id, block: block.id), blockID: block.id, title: title,
        level: min(3, max(1, block.headingLevel ?? 2)))
    }
  }
}
