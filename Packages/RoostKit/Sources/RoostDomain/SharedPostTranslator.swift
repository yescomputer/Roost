import Foundation
import RoostIdentity

/// Bounded, session-owned reuse across previews and details; failures remain retryable.
public actor SharedPostTranslator: PostTranslating {
  private struct Key: Hashable {
    let owner: AccountRef
    let post: PostIdentity
    let revision: String
    let target: String
    init(_ request: PostTranslationRequest) {
      owner = request.owner
      post = request.post
      revision = request.textRevision
      target = request.target
    }
  }
  private let source: any PostTranslating
  private var cache: [Key: Translation] = [:]
  private var order: [Key] = []
  public init(source: any PostTranslating) { self.source = source }
  public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    let key = Key(request)
    if let saved = cache[key] { return saved }
    let result = try await source.translate(request)
    guard result.applies(to: request.textRevision) else { throw .failed }
    if cache[key] == nil { order.append(key) }
    cache[key] = result
    while order.count > 128 { cache.removeValue(forKey: order.removeFirst()) }
    return result
  }
}
