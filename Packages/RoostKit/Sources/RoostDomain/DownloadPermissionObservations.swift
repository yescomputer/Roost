import RoostIdentity

/// Download authority follows the HTTP attempt, independently of a page consumer's order.
/// Other media fields keep their existing timeline ordering and attribution rules.
struct DownloadPermissionObservations: Sendable {
  private var installed: [MediaIdentity: RequestObservation] = [:]

  mutating func merge(
    _ media: [Media], previous: [Media], incoming: [Media], observation: RequestObservation?
  ) -> [Media] {
    guard let observation else { return media }
    let previous = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let incoming = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return media.map { item in
      let old = previous[item.id]
      guard let candidate = incoming[item.id], let permission = candidate.allowDownload else {
        return item.replacingDownloadPermission(old?.allowDownload ?? item.allowDownload)
      }
      if let earlier = installed[item.id], earlier.owner == observation.owner {
        if earlier.clock != observation.clock || observation.sequence < earlier.sequence {
          return item.replacingDownloadPermission(old?.allowDownload)
        }
        if observation.sequence == earlier.sequence {
          return item.replacingDownloadPermission(
            old?.allowDownload == false || !permission ? false : old?.allowDownload ?? permission)
        }
      }
      if old?.allowDownload == false, permission, candidate.downloadPermissionIsComplete != true {
        return item.replacingDownloadPermission(false)
      }
      installed[item.id] = observation
      return item.replacingDownloadPermission(
        permission, complete: candidate.downloadPermissionIsComplete)
    }
  }

  mutating func merge(
    _ article: ArticlePreview?, previous: ArticlePreview?, incoming: ArticlePreview?,
    observation: RequestObservation?
  ) -> ArticlePreview? {
    guard let article, let body = article.body else { return article }
    let merged = merge(
      body.media, previous: previous?.body?.media ?? [], incoming: incoming?.body?.media ?? [],
      observation: observation)
    let items = Dictionary(merged.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return ArticlePreview(
      id: article.id, title: article.title, preview: article.preview,
      body: ArticleBody(
        blocks: body.blocks.map { block in
          ArticleBlock(
            id: block.id, kind: block.kind, text: block.text,
            media: block.media.map { items[$0.id] ?? $0 }, sources: block.sources,
            ordinal: block.ordinal, headingLevel: block.headingLevel,
            embeddedPost: block.embeddedPost)
        }, cover: body.cover.map { items[$0.id] ?? $0 }),
      readingStatus: article.readingStatus, fetchedAt: article.fetchedAt)
  }
}
