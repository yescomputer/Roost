public import RoostIdentity

/// What X says the posting account holds: the products of its claims and the client feature
/// switches the claims grant. Only these grant longer posts or videos; a verification mark on the
/// profile, or a switch that only appears in the global configuration, grants nothing.
public nonisolated struct ComposeAccountClaims: Sendable, Equatable {
  /// The last `:`-separated segment of each claim (`…:premium-basic` → `premium-basic`).
  public let products: Set<String>
  /// The feature names of `client_feature_switch/<feature>/true` resources.
  public let grants: Set<String>

  public static let none = ComposeAccountClaims(products: [], grants: [])

  public init(products: Set<String>, grants: Set<String>) {
    self.products = products
    self.grants = grants
  }

  /// Builds the sets from the claims' and resources' identifiers as X sends them. A resource
  /// grants only in the exact three-part form whose last part is `true`; other resource kinds,
  /// `false` and anything malformed are ignored.
  public init(claimIDs: [String], resourceIDs: [String]) {
    var products: Set<String> = []
    for id in claimIDs {
      guard let product = id.split(separator: ":", omittingEmptySubsequences: false).last,
        !product.isEmpty
      else { continue }
      products.insert(String(product))
    }
    var grants: Set<String> = []
    for id in resourceIDs {
      let parts = id.split(separator: "/", omittingEmptySubsequences: false)
      guard parts.count == 3, parts[0] == "client_feature_switch", parts[2] == "true",
        !parts[1].isEmpty
      else { continue }
      grants.insert(String(parts[1]))
    }
    self.init(products: products, grants: grants)
  }
}

/// The posting account's feature configuration as X serves it: switch names to values, with any
/// `{ "value": … }` wrapper removed.
public nonisolated struct ComposeFeatureConfig: Sendable, Equatable {
  public let values: [String: JSONValue]

  public init(values: [String: JSONValue]) { self.values = values }

  /// Reads the account's table from `featureSwitch.user.config`, else from a top-level `config`.
  /// Nil when neither is an object: a configuration that cannot be recognized is a failed read,
  /// not an empty one that would fall back to defaults.
  public init?(settings root: JSONValue) {
    guard
      let table = root.at(["featureSwitch", "user", "config"])?.objectValue
        ?? root.at(["config"])?.objectValue
    else { return nil }
    var values: [String: JSONValue] = [:]
    values.reserveCapacity(table.count)
    for (key, entry) in table {
      if case .object(let wrapper) = entry, let value = wrapper["value"] {
        values[key] = value
      } else {
        values[key] = entry
      }
    }
    self.init(values: values)
  }

  func isOn(_ key: String) -> Bool { values[key] == .bool(true) }

  /// The first usable number among `keys`, in order: booleans, non-numbers, non-finite and
  /// non-positive values are skipped. The value is truncated to a whole number of at least 1 and
  /// kept within `upperBound`.
  func number(_ keys: [String], upperBound: Int) -> Int? {
    for key in keys {
      switch values[key] {
      case .integer(let value) where value > 0:
        return Int(min(value, Int64(upperBound)))
      case .number(let value) where value.isFinite && value > 0:
        if value >= Double(upperBound) { return upperBound }
        return max(1, Int(value.rounded(.towardZero)))
      default: continue
      }
    }
    return nil
  }
}

/// What the posting account may publish on X, as far as its claims and configuration tell: the
/// character, video size and video length limits, and whether X would treat its posts as long
/// posts and its videos as long videos. Long posts and long videos are decided separately.
public nonisolated struct ComposeCapabilities: Sendable, Equatable {
  public let maximumTextLength: Int
  public let maximumVideoBytes: Int64
  public let maximumVideoDuration: Duration
  public let allowsLongPosts: Bool
  public let usesLongVideoEndpoint: Bool

  public init(
    maximumTextLength: Int, maximumVideoBytes: Int64, maximumVideoDuration: Duration,
    allowsLongPosts: Bool, usesLongVideoEndpoint: Bool
  ) {
    self.maximumTextLength = maximumTextLength
    self.maximumVideoBytes = maximumVideoBytes
    self.maximumVideoDuration = maximumVideoDuration
    self.allowsLongPosts = allowsLongPosts
    self.usesLongVideoEndpoint = usesLongVideoEndpoint
  }

  /// Whether either extension beyond an ordinary account was recognized.
  public var hasExtendedLimits: Bool { allowsLongPosts || usesLongVideoEndpoint }

  /// Products whose claim grants long posts.
  public static let longPostProducts: Set<String> = [
    "premium-basic", "premium-plus", "rogue-one-prod-2",
    "verified-organizations-affiliate-prod-1", "verified-organizations-affiliate-prod-1-1",
    "verified-organizations-prod-1-3", "verified-organizations-prod-1-2",
    "verified-organizations-prod-1", "verified-organizations-gov-affiliate-prod-1",
    "verified-organizations-gov-prod-1-2", "verified-organizations-gov-prod-1",
    "verified-organizations-prod-1-1",
  ]
  /// Granted switches that allow long posts on their own.
  public static let longPostGrants: Set<String> = [
    "longform_notetweets_composition_enabled", "subscriptions_longer_tweets",
    "blue_longer_tweets_enabled",
  ]
  /// Long videos need this switch both granted and on in the configuration…
  public static let longVideoGrant = "subscriptions_long_video_upload"
  /// …or this one on in the configuration.
  public static let longVideoSwitch = "blue_longer_video_enabled"

  static let ordinaryTextLength = 280
  static let longTextKeys = [
    "longform_notetweets_max_weighted_character_length", "longform_notetweets_max_tweet_length",
  ]
  static let longTextLength = 25_000
  static let ordinaryVideoPrefix = "media_async_upload_max_video_"
  static let longVideoPrefix = "media_async_upload_longer_video_max_video_"
  /// Guards against an implausible configuration; never shown as an allowance.
  static let videoMebibytesBound = 16_384
  static let videoSecondsBound = 14_400

  /// The limits for `claims` under `config`. Missing or unusable numbers take the defaults of
  /// their branch: 280 characters (25,000 for long posts), 512 MiB and 140 seconds (1,024 MiB
  /// and 600 seconds for long videos).
  public static func evaluate(claims: ComposeAccountClaims, config: ComposeFeatureConfig) -> Self {
    let allowsLongPosts =
      !claims.products.isDisjoint(with: longPostProducts)
      || !claims.grants.isDisjoint(with: longPostGrants)
    let usesLongVideo =
      (claims.grants.contains(longVideoGrant) && config.isOn(longVideoGrant))
      || config.isOn(longVideoSwitch)
    let text =
      allowsLongPosts
      ? config.number(longTextKeys, upperBound: longTextLength) ?? longTextLength
      : ordinaryTextLength
    let prefix = usesLongVideo ? longVideoPrefix : ordinaryVideoPrefix
    let mebibytes =
      config.number([prefix + "size"], upperBound: videoMebibytesBound)
      ?? (usesLongVideo ? 1_024 : 512)
    let seconds =
      config.number([prefix + "duration"], upperBound: videoSecondsBound)
      ?? (usesLongVideo ? 600 : 140)
    return ComposeCapabilities(
      maximumTextLength: text, maximumVideoBytes: Int64(mebibytes) << 20,
      maximumVideoDuration: .seconds(seconds), allowsLongPosts: allowsLongPosts,
      usesLongVideoEndpoint: usesLongVideo)
  }
}

/// One read of the posting account: its claims and the configuration they are judged under.
public nonisolated struct ComposeCapabilityInputs: Sendable, Equatable {
  public let owner: AccountRef
  public let claims: ComposeAccountClaims
  public let config: ComposeFeatureConfig

  public init(owner: AccountRef, claims: ComposeAccountClaims, config: ComposeFeatureConfig) {
    self.owner = owner
    self.claims = claims
    self.config = config
  }
}

/// Why the limits could not be read, beyond a request's own failure.
public nonisolated enum ComposeCapabilitiesError: Error, Sendable, Equatable {
  /// This account or build has no reviewed way to read them.
  case unavailable
  /// X's answer about the account's claims had no recognizable shape.
  case claimsUnrecognized
  /// X's feature configuration for the account could not be found.
  case configurationUnrecognized
}

public protocol ComposeCapabilitiesReading: Sendable {
  /// Reads `owner`'s claims and configuration. Read-only.
  func read(owner: AccountRef) async throws -> ComposeCapabilityInputs
}
