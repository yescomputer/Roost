import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class SearchLanguagesModel {
  public let owner: AccountRef?
  public private(set) var values: [SupportedLanguage] = []
  public private(set) var loading = false
  public private(set) var failed = false
  private var generation = UUID()
  public init(owner: AccountRef? = nil) { self.owner = owner }
  /// Ends the read under way; the languages already read stay for the next opening.
  public func stop() {
    generation = UUID()
    loading = false
  }
  /// Reads once per account; later openings use the list already read.
  public func loadIfNeeded(owner: AccountRef, source: (any SearchLanguageReading)?) async {
    guard values.isEmpty || failed else { return }
    await load(owner: owner, source: source)
  }
  public func load(owner: AccountRef, source: (any SearchLanguageReading)?) async {
    guard self.owner == owner else { return }
    let ticket = UUID()
    generation = ticket
    let previous = values
    loading = true
    failed = false
    do {
      guard let source else { throw PostManagementError.unavailable }
      let result = try await source.languages(owner: owner)
      guard generation == ticket, self.owner == owner else { return }
      try Task.checkCancellation()
      let old = Dictionary(uniqueKeysWithValues: previous.map { ($0.code, $0) })
      values = result.map { value in
        SupportedLanguage(
          code: value.code, name: value.name ?? old[value.code]?.name,
          localName: value.localName ?? old[value.code]?.localName,
          status: value.status ?? old[value.code]?.status)
      }
      loading = false
    } catch {
      guard generation == ticket, self.owner == owner else { return }
      loading = false
      failed = !Task.isCancelled
    }
  }
}
