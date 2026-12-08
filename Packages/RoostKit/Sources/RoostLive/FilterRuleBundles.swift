import CryptoKit
public import Foundation
public import RoostDomain
import RoostIdentity
public import RoostNetworking
import RoostPlatform

/// External rule bundles for one scope (SETTINGS-06). An update downloads every declared
/// resource, verifies each size and digest, compiles the rules, and only then replaces that
/// source's bundle. Any failure keeps the previous bundle active and is recorded.
public actor FilterRuleBundles {
  public static let maximumResourceBytes = 2 * 1024 * 1024
  private let transport: any HTTPTransport
  private var bundles: [String: VerifiedFilterBundle]
  private var generations: [String: UInt64] = [:]
  public private(set) var failures: [String: FilterBundleFailure] = [:]

  public init(transport: any HTTPTransport, restoring saved: [VerifiedFilterBundle] = []) {
    self.transport = transport
    bundles = Dictionary(saved.map { ($0.manifest.source.id, $0) }, uniquingKeysWith: { $1 })
  }

  public func bundle(for source: String) -> VerifiedFilterBundle? { bundles[source] }
  public var all: [VerifiedFilterBundle] {
    bundles.values.sorted {
      $0.manifest.source.id.utf8.lexicographicallyPrecedes($1.manifest.source.id.utf8)
    }
  }
  /// Every active external rule; the rule set orders them canonically.
  public var rules: [FilterRule] { all.flatMap(\.rules) }

  public func remove(_ source: String) {
    generations[source, default: 0] += 1
    bundles.removeValue(forKey: source)
    failures.removeValue(forKey: source)
  }

  @discardableResult
  public func update(_ manifest: FilterRuleBundleManifest, now: Date = Date()) async -> Result<
    VerifiedFilterBundle, FilterBundleFailure
  > {
    let source = manifest.source.id
    generations[source, default: 0] += 1
    let generation = generations[source, default: 0]
    let outcome = await Self.verify(manifest, transport: transport, now: now)
    guard generations[source] == generation else { return .failure(.superseded) }
    switch outcome {
    case .success(let bundle):
      bundles[source] = bundle
      failures.removeValue(forKey: source)
    case .failure(let failure):
      failures[source] = failure
    }
    return outcome
  }

  /// Download, then verify, then compile; the caller commits only a complete success.
  @concurrent
  public nonisolated static func verify(
    _ manifest: FilterRuleBundleManifest, transport: any HTTPTransport, now: Date
  ) async -> Result<VerifiedFilterBundle, FilterBundleFailure> {
    guard valid(manifest) else { return .failure(.invalidManifest) }
    var bodies: [Data] = []
    for resource in manifest.resources {
      var request = URLRequest(url: resource.url)
      request.cachePolicy = .reloadIgnoringLocalCacheData
      do {
        let response = try await transport.send(
          request, maximumBytes: resource.byteCount, priority: .background)
        guard response.status == 200, response.url == resource.url else {
          return .failure(.download(resource: resource.name))
        }
        bodies.append(response.body)
      } catch is CancellationError {
        return .failure(.cancelled)
      } catch TransportError.responseTooLarge {
        return .failure(.sizeMismatch(resource: resource.name))
      } catch {
        return .failure(.download(resource: resource.name))
      }
    }
    for (resource, body) in zip(manifest.resources, bodies) {
      guard body.count == resource.byteCount else {
        return .failure(.sizeMismatch(resource: resource.name))
      }
      guard matches(body, resource.digest) else {
        return .failure(.digestMismatch(resource: resource.name))
      }
    }
    var rules: [FilterRule] = []
    for (resource, body) in zip(manifest.resources, bodies) {
      guard
        let parsed = parse(
          body, resource: resource, source: manifest.source, from: rules.count)
      else { return .failure(.invalidContent(resource: resource.name)) }
      rules += parsed
    }
    if case .failure(let failure) = FilterRuleSet.compile(rules) {
      return .failure(.rejectedRules(failure.reports))
    }
    return .success(VerifiedFilterBundle(manifest: manifest, rules: rules, verifiedAt: now))
  }

  private nonisolated static func valid(_ manifest: FilterRuleBundleManifest) -> Bool {
    let names = manifest.resources.map(\.name)
    return !manifest.version.isEmpty && !manifest.source.id.isEmpty
      && !manifest.resources.isEmpty && Set(names).count == names.count
      && manifest.resources.allSatisfy { resource in
        let hexLength: Int
        let hex: String
        switch resource.digest {
        case .sha256(let value): (hexLength, hex) = (64, value)
        case .gitBlobSHA1(let value): (hexLength, hex) = (40, value)
        }
        return resource.url.scheme == "https" && resource.url.host?.isEmpty == false
          && resource.url.user == nil && resource.url.password == nil
          && (1...maximumResourceBytes).contains(resource.byteCount) && hex.count == hexLength
          && hex.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
      }
  }

  private nonisolated static func matches(_ body: Data, _ digest: FilterRuleBundleManifest.Digest)
    -> Bool
  {
    switch digest {
    case .sha256(let expected):
      return hex(SHA256.hash(data: body)) == expected
    case .gitBlobSHA1(let expected):
      var object = Data("blob \(body.count)\u{0}".utf8)
      object.append(body)
      return hex(Insecure.SHA1.hash(data: object)) == expected
    }
  }

  private nonisolated static func hex(_ digest: some Digest) -> String {
    digest.lowercaseHex
  }

  private nonisolated struct Document: Decodable {
    struct Entry: Decodable {
      let id: String
      let kind: FilterExpression.Kind
      let source: String
      let caseInsensitive: Bool?
      let fields: [String]?
      let action: FilterAction?
      let priority: Int?
    }
    let format: Int
    let rules: [Entry]
  }

  /// Rules keep their order in the manifest's resource order, then within each resource.
  private nonisolated static func parse(
    _ body: Data, resource: FilterRuleBundleManifest.Resource, source: FilterRuleSource,
    from start: Int
  ) -> [FilterRule]? {
    switch resource.format {
    case .roostJSON:
      guard let document = try? JSONDecoder().decode(Document.self, from: body),
        document.format == 1
      else { return nil }
      var rules: [FilterRule] = []
      for (index, entry) in document.rules.enumerated() {
        var fields: FilterFields = []
        for name in entry.fields ?? ["text"] {
          switch name {
          case "text": fields.insert(.text)
          case "authorName": fields.insert(.authorName)
          case "authorHandle": fields.insert(.authorHandle)
          default: return nil
          }
        }
        guard !entry.id.isEmpty, !fields.isEmpty else { return nil }
        rules.append(
          FilterRule(
            id: entry.id, source: source, order: start + index, priority: entry.priority ?? 0,
            expression: FilterExpression(
              kind: entry.kind, source: entry.source,
              caseInsensitive: entry.caseInsensitive ?? true),
            fields: fields, action: entry.action ?? .hide))
      }
      return rules
    case .keywordLines:
      guard let text = String(data: body, encoding: .utf8) else { return nil }
      var rules: [FilterRule] = []
      for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false)
        .enumerated()
      {
        let keyword = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !keyword.hasPrefix("#") else { continue }
        rules.append(
          FilterRule(
            id: "\(resource.name):\(index + 1)", source: source, order: start + rules.count,
            expression: FilterExpression(kind: .keyword, source: keyword)))
      }
      return rules
    }
  }
}
