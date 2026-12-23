public import Foundation

/// Parsed dot-separated version for comparing the installed build against GitHub Releases.
public nonisolated struct AppVersion: Sendable, Hashable, Comparable {
  public let core: [Int]
  public let prerelease: [String]
  public let raw: String

  public init?(_ string: String) {
    var trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.first == "v" || trimmed.first == "V" {
      trimmed.removeFirst()
    }
    guard !trimmed.isEmpty else { return nil }
    let withoutBuild =
      trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
      .first.map(String.init) ?? trimmed
    let pieces = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    let corePart = String(pieces[0])
    let coreStrings = corePart.split(separator: ".", omittingEmptySubsequences: false)
    guard !coreStrings.isEmpty, coreStrings.count <= 6 else { return nil }
    var numbers: [Int] = []
    numbers.reserveCapacity(coreStrings.count)
    for segment in coreStrings {
      guard !segment.isEmpty, segment.allSatisfy(\.isASCII), segment.allSatisfy(\.isNumber),
        let value = Int(segment), value >= 0
      else { return nil }
      numbers.append(value)
    }
    let prereleaseIdentifiers: [String]
    if pieces.count == 2 {
      let rawIdentifiers = pieces[1].split(separator: ".", omittingEmptySubsequences: false)
      guard !rawIdentifiers.isEmpty, rawIdentifiers.allSatisfy({ !$0.isEmpty }) else { return nil }
      prereleaseIdentifiers = rawIdentifiers.map(String.init)
    } else {
      prereleaseIdentifiers = []
    }
    self.core = numbers
    self.prerelease = prereleaseIdentifiers
    self.raw = withoutBuild
  }

  public var displayTag: String { "V" + raw }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.normalizedCore == rhs.normalizedCore && lhs.prerelease == rhs.prerelease
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(normalizedCore)
    hasher.combine(prerelease)
  }

  public static func < (lhs: Self, rhs: Self) -> Bool {
    let count = max(lhs.core.count, rhs.core.count)
    for index in 0..<count {
      let left = index < lhs.core.count ? lhs.core[index] : 0
      let right = index < rhs.core.count ? rhs.core[index] : 0
      if left != right { return left < right }
    }
    switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
    case (true, true): return false
    case (true, false): return false
    case (false, true): return true
    case (false, false):
      let shared = min(lhs.prerelease.count, rhs.prerelease.count)
      for index in 0..<shared {
        let left = lhs.prerelease[index]
        let right = rhs.prerelease[index]
        if left == right { continue }
        switch (Int(left), Int(right)) {
        case (let l?, let r?): return l < r
        case (.some, .none): return true
        case (.none, .some): return false
        case (.none, .none): return left < right
        }
      }
      return lhs.prerelease.count < rhs.prerelease.count
    }
  }

  private var normalizedCore: [Int] {
    var trimmed = core
    while trimmed.count > 1, trimmed.last == 0 {
      trimmed.removeLast()
    }
    return trimmed
  }
}

/// Verified metadata for a newer public release on GitHub.
public nonisolated struct AppReleaseInfo: Sendable, Equatable {
  public let version: AppVersion
  public let tagName: String
  public let releaseURL: URL
  public let title: String?

  public init(version: AppVersion, tagName: String, releaseURL: URL, title: String? = nil) {
    self.version = version
    self.tagName = tagName
    self.releaseURL = releaseURL
    self.title = title
  }
}

public nonisolated enum AppUpdateFailure: Error, Sendable, Equatable {
  case noRelease
  case rateLimited
  case network
  case unexpectedResponse
  case cancelled
}

public nonisolated enum AppUpdateCheckOutcome: Sendable, Equatable {
  case upToDate(currentVersion: String)
  case updateAvailable(AppReleaseInfo)
  case failed(AppUpdateFailure)
}

public nonisolated enum AppUpdateMetadata {
  public static let repositoryOwner = "yescomputer"
  public static let repositoryName = "Roost"
  public static let repositoryURL = URL(string: "https://github.com/yescomputer/Roost")!
  /// The bug form with its `version` and `os` fields filled in; the names are the field ids in
  /// `.github/ISSUE_TEMPLATE/bug_report.yml`.
  public static func bugReportURL(version: String, system: String) -> URL {
    repositoryURL.appending(path: "issues/new").appending(queryItems: [
      URLQueryItem(name: "template", value: "bug_report.yml"),
      URLQueryItem(name: "version", value: version),
      URLQueryItem(name: "os", value: system),
    ])
  }

  public static func currentVersion(from bundle: Bundle = .main) -> String {
    let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? "1.0.0" : trimmed
  }

  public static func currentBuild(from bundle: Bundle = .main) -> String? {
    let raw = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }
}
