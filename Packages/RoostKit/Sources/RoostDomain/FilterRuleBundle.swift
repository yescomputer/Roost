public import Foundation

/// A pinned external rule source: its version (for example a Git commit) and every resource it
/// may contain, each with a declared size and digest. Nothing outside the manifest is fetched.
public struct FilterRuleBundleManifest: Sendable, Codable, Hashable {
  public enum Format: String, Sendable, Codable {
    /// `{"format": 1, "rules": [...]}` with explicit identifiers and options.
    case roostJSON
    /// One keyword per line; `#` starts a comment line.
    case keywordLines
  }
  public enum Digest: Sendable, Codable, Hashable {
    case sha256(String)
    /// Git's blob object hash, as listed by a repository tree at the pinned commit.
    case gitBlobSHA1(String)
  }
  public struct Resource: Sendable, Codable, Hashable {
    public let name: String
    public let url: URL
    public let byteCount: Int
    public let digest: Digest
    public let format: Format
    public init(name: String, url: URL, byteCount: Int, digest: Digest, format: Format) {
      self.name = name
      self.url = url
      self.byteCount = byteCount
      self.digest = digest
      self.format = format
    }
  }
  public let source: FilterRuleSource
  public let version: String
  public let resources: [Resource]
  /// Where the manifest came from, so it can be pinned again later; absent in older rows.
  public let github: GitHubRuleFile?
  public init(
    source: FilterRuleSource, version: String, resources: [Resource],
    github: GitHubRuleFile? = nil
  ) {
    self.source = source
    self.version = version
    self.resources = resources
    self.github = github
  }
}

/// One rule file in a public GitHub repository. `reference` is what the user chose (a branch,
/// tag or commit); every download is pinned to the commit it pointed to at that moment.
public struct GitHubRuleFile: Sendable, Codable, Hashable {
  public let owner: String
  public let repository: String
  public let path: String
  public let reference: String
  public let format: FilterRuleBundleManifest.Format

  /// Trims the fields and returns nil unless each one is a plain GitHub name, ref or path.
  public init?(
    owner: String, repository: String, path: String, reference: String,
    format: FilterRuleBundleManifest.Format
  ) {
    let reference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
    self.owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
    self.repository = repository.trimmingCharacters(in: .whitespacesAndNewlines)
    self.path = String(
      path.trimmingCharacters(in: .whitespacesAndNewlines).trimmingPrefix("/"))
    self.reference = Self.isCommit(reference.lowercased()) ? reference.lowercased() : reference
    self.format = format
    guard isValid else { return nil }
  }

  /// Reads a `github.com/…/blob/<ref>/<path>` or `raw.githubusercontent.com/…/<ref>/<path>`
  /// link. The ref is taken as one path segment; a ref containing `/` is entered by hand.
  public init?(link: String, format: FilterRuleBundleManifest.Format? = nil) {
    guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
      url.scheme?.lowercased() == "https", let host = url.host()?.lowercased()
    else { return nil }
    var parts = url.pathComponents.filter { $0 != "/" }
    switch host {
    case "github.com", "www.github.com":
      guard parts.count >= 5, ["blob", "raw"].contains(parts[2]) else { return nil }
      parts.remove(at: 2)
    case "raw.githubusercontent.com":
      // `refs/heads/<branch>` and `refs/tags/<tag>` name the same ref as the bare name.
      if parts.count >= 6, parts[2] == "refs", ["heads", "tags"].contains(parts[3]) {
        parts.removeSubrange(2...3)
      }
      guard parts.count >= 4 else { return nil }
    default: return nil
    }
    let path = parts[3...].joined(separator: "/")
    self.init(
      owner: parts[0], repository: parts[1], path: path, reference: parts[2],
      format: format ?? (path.lowercased().hasSuffix(".json") ? .roostJSON : .keywordLines))
  }

  /// One source per file; GitHub names are case-insensitive, paths are not.
  public var sourceID: String {
    "github:\(owner.lowercased())/\(repository.lowercased())/\(path)"
  }

  /// A full commit hash is already pinned; a branch or tag is resolved on every update.
  public var pinsCommit: Bool { Self.isCommit(reference) }

  public var isValid: Bool {
    let ownerCharacters = owner.unicodeScalars.allSatisfy {
      $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-")
    }
    let repositoryCharacters = repository.unicodeScalars.allSatisfy {
      $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
    }
    let referenceCharacters = reference.unicodeScalars.allSatisfy {
      $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._/-".unicodeScalars.contains($0))
    }
    let segments = path.split(separator: "/", omittingEmptySubsequences: false)
    return (1...39).contains(owner.count) && ownerCharacters && !owner.hasPrefix("-")
      && !owner.hasSuffix("-") && (1...100).contains(repository.count) && repositoryCharacters
      && repository != "." && repository != ".." && (1...255).contains(reference.count)
      && referenceCharacters && !reference.contains("..") && !reference.hasPrefix("/")
      && !reference.hasSuffix("/") && !reference.contains("//")
      && (1...1024).contains(path.utf8.count)
      && segments.allSatisfy { segment in
        !segment.isEmpty && segment != "." && segment != ".."
          && !segment.unicodeScalars.contains {
            $0 == "\\" || CharacterSet.controlCharacters.contains($0)
          }
      }
  }

  private static func isCommit(_ value: String) -> Bool {
    value.utf8.count == 40 && value.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
  }
}

/// Why an update left the previous bundle in place.
public enum FilterBundleFailure: Error, Sendable, Equatable, Codable {
  case invalidManifest
  case download(resource: String)
  case sizeMismatch(resource: String)
  case digestMismatch(resource: String)
  case invalidContent(resource: String)
  case rejectedRules([FilterRuleRejectionReport])
  case cancelled
  /// A newer update of the same source started; its outcome decides.
  case superseded
}

public struct VerifiedFilterBundle: Sendable, Codable, Equatable {
  public let manifest: FilterRuleBundleManifest
  public let rules: [FilterRule]
  public let verifiedAt: Date
  public init(manifest: FilterRuleBundleManifest, rules: [FilterRule], verifiedAt: Date) {
    self.manifest = manifest
    self.rules = rules
    self.verifiedAt = verifiedAt
  }
}
