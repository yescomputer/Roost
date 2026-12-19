import Foundation
import RoostDomain

/// Keep whitespace at split points out of services that trim their input and output.
struct ArticleSegment: Sendable {
  let separator: String
  let text: String

  static func split(_ text: String) -> [ArticleSegment] {
    var rest = text[...]
    var parts: [ArticleSegment] = []
    while !rest.isEmpty {
      let separator = rest.prefix(while: \.isWhitespace)
      rest = rest[separator.endIndex...]
      guard !rest.isEmpty else { break }
      let window = rest.prefix(700)
      var end = window.endIndex
      if end < rest.endIndex {
        // Prefer a sentence ending in the final half, then a word boundary.
        let tail = window.dropFirst(350)
        if let stop = tail.lastIndex(where: { ".!?。！？".contains($0) }) {
          end = rest.index(after: stop)
        } else if let space = window.lastIndex(where: \.isWhitespace) {
          end = space
        }
      }
      while end > rest.startIndex, rest[rest.index(before: end)].isWhitespace {
        rest.formIndex(before: &end)
      }
      parts.append(Self(separator: String(separator), text: String(rest[..<end])))
      rest = rest[end...]
    }
    return parts
  }
}

/// Collect simultaneous paragraph cache misses only within the same article and language pair.
/// Each caller still owns one complete paragraph, including its retry and cache entry.
actor ArticleTranslationBatcher {
  typealias Translate =
    @Sendable (PostTranslationRequest, [String]) async throws(PostTranslationError) -> [String]

  private struct Item {
    let id: UUID
    let request: PostTranslationRequest
    let texts: [String]
    let continuation: CheckedContinuation<Result<[String], PostTranslationError>, Never>
  }

  private struct Batch {
    var items: [Item]
    let task: Task<Void, Never>
    var sent = false

    func accepts(_ request: PostTranslationRequest, texts: [String]) -> Bool {
      guard !sent, let first = items.first?.request,
        first.owner == request.owner, first.post == request.post, first.target == request.target,
        first.providerKey == request.providerKey,
        first.configurationFingerprint == request.configurationFingerprint,
        first.articleSourceLanguage == request.articleSourceLanguage
      else { return false }
      let combined = items.flatMap(\.texts) + texts
      return combined.count <= 4 && combined.reduce(0) { $0 + $1.count } <= 1600
    }
  }

  private let send: Translate
  private var batches: [UUID: Batch] = [:]

  init(send: @escaping Translate) {
    self.send = send
  }

  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    guard let text = request.sourceText, !Task.isCancelled else { throw .failed }
    var segments = ArticleSegment.split(text)[...]
    guard !segments.isEmpty else { throw .failed }
    var result = ""
    while !segments.isEmpty {
      guard !Task.isCancelled else { throw .failed }
      var count = 0
      let parts = segments.prefix(4).prefix { part in
        count += part.text.count
        return count <= 1600
      }
      let texts = parts.map(\.text)
      let outputs = try await submit(request, texts: texts).get()
      for (part, output) in zip(parts, outputs) {
        result += part.separator + output
      }
      segments = segments.dropFirst(parts.count)
    }
    if let end = text.lastIndex(where: { !$0.isWhitespace }) {
      result += text[text.index(after: end)...]
    }
    return Translation(
      sourceRevision: request.textRevision, text: result,
      detectedSource: request.articleSourceLanguage, provider: request.providerKey)
  }

  private func submit(_ request: PostTranslationRequest, texts: [String]) async
    -> Result<[String], PostTranslationError>
  {
    let id = UUID()
    let existing = batches.first { $0.value.accepts(request, texts: texts) }?.key
    let key = existing ?? UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let item = Item(id: id, request: request, texts: texts, continuation: continuation)
        if existing != nil {
          batches[key]?.items.append(item)
        } else {
          let task = Task {
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
            await dispatch(key)
          }
          batches[key] = Batch(items: [item], task: task)
        }
      }
    } onCancel: {
      Task { await self.cancel(id, in: key) }
    }
  }

  private func cancel(_ id: UUID, in key: UUID) {
    guard let index = batches[key]?.items.firstIndex(where: { $0.id == id }),
      let item = batches[key]?.items.remove(at: index)
    else { return }
    item.continuation.resume(returning: .failure(.failed))
    if batches[key]?.items.isEmpty == true {
      batches.removeValue(forKey: key)?.task.cancel()
    }
  }

  private func dispatch(_ key: UUID) async {
    guard let items = batches[key]?.items, let first = items.first else { return }
    batches[key]?.sent = true
    let texts = items.flatMap(\.texts)
    let outcome: Result<[String], PostTranslationError>
    do throws(PostTranslationError) {
      let values = try await send(first.request, texts)
      guard values.count == texts.count,
        values.allSatisfy({ TranslationPrompt.sanitizeModelOutput($0) != nil })
      else { throw PostTranslationError.invalidOutput }
      outcome = .success(values)
    } catch {
      outcome = .failure(error)
    }
    // Responses still include slots belonging to callers cancelled during the request.
    guard let live = batches.removeValue(forKey: key) else { return }
    var offset = 0
    for item in items {
      defer { offset += item.texts.count }
      guard live.items.contains(where: { $0.id == item.id }) else { continue }
      item.continuation.resume(
        returning: outcome.map { Array($0[offset..<(offset + item.texts.count)]) })
    }
  }
}
