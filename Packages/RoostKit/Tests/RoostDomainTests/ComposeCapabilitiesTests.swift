import RoostIdentity
import Testing

@testable import RoostDomain

/// The posting account's limits from synthetic claims and configurations: long posts and long
/// videos are decided apart, numbers come from the branch they belong to, and only the
/// account's own grants count.
struct ComposeCapabilitiesTests {
  private func config(_ values: [String: JSONValue] = [:]) -> ComposeFeatureConfig {
    ComposeFeatureConfig(values: values)
  }

  private func expect(
    _ result: ComposeCapabilities, text: Int, mebibytes: Int64, seconds: Int64,
    longPosts: Bool, longVideo: Bool, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(result.maximumTextLength == text, sourceLocation: sourceLocation)
    #expect(result.maximumVideoBytes == mebibytes * 1_048_576, sourceLocation: sourceLocation)
    #expect(result.maximumVideoDuration == .seconds(seconds), sourceLocation: sourceLocation)
    #expect(result.allowsLongPosts == longPosts, sourceLocation: sourceLocation)
    #expect(result.usesLongVideoEndpoint == longVideo, sourceLocation: sourceLocation)
  }

  // MARK: The seven cases of the decision table

  @Test func nothingRecognizedKeepsTheOrdinaryLimits() {
    expect(
      .evaluate(claims: .none, config: config()), text: 280, mebibytes: 512, seconds: 140,
      longPosts: false, longVideo: false)
  }

  @Test func aRecognizedProductAloneAllowsLongPostsOnly() {
    let claims = ComposeAccountClaims(claimIDs: ["subscription:premium-basic"], resourceIDs: [])
    expect(
      .evaluate(claims: claims, config: config()), text: 25_000, mebibytes: 512, seconds: 140,
      longPosts: true, longVideo: false)
  }

  @Test func aLongPostSwitchOnlyInTheConfigurationGrantsNothing() {
    let switches: [String: JSONValue] = [
      "longform_notetweets_composition_enabled": .bool(true),
      "subscriptions_longer_tweets": .bool(true), "blue_longer_tweets_enabled": .bool(true),
    ]
    expect(
      .evaluate(claims: .none, config: config(switches)), text: 280, mebibytes: 512, seconds: 140,
      longPosts: false, longVideo: false)
  }

  @Test func aLongVideoGrantWithoutItsSwitchOnGrantsNothing() {
    let claims = ComposeAccountClaims(
      claimIDs: [], resourceIDs: ["client_feature_switch/subscriptions_long_video_upload/true"])
    for value: JSONValue? in [nil, .bool(false), .string("true")] {
      var values: [String: JSONValue] = [:]
      values["subscriptions_long_video_upload"] = value
      expect(
        .evaluate(claims: claims, config: config(values)), text: 280, mebibytes: 512,
        seconds: 140, longPosts: false, longVideo: false)
    }
  }

  @Test func aLongVideoGrantWithItsSwitchOnUsesLongVideo() {
    let claims = ComposeAccountClaims(
      claimIDs: [], resourceIDs: ["client_feature_switch/subscriptions_long_video_upload/true"])
    expect(
      .evaluate(
        claims: claims, config: config(["subscriptions_long_video_upload": .bool(true)])),
      text: 280, mebibytes: 1_024, seconds: 600, longPosts: false, longVideo: true)
  }

  @Test func theBlueLongerVideoSwitchAloneUsesLongVideo() {
    expect(
      .evaluate(claims: .none, config: config(["blue_longer_video_enabled": .bool(true)])),
      text: 280, mebibytes: 1_024, seconds: 600, longPosts: false, longVideo: true)
  }

  @Test func aLongPostGrantWithEitherLongVideoPathUsesBoth() {
    let grant = "client_feature_switch/subscriptions_longer_tweets/true"
    let video = "client_feature_switch/subscriptions_long_video_upload/true"
    let granted = ComposeAccountClaims(claimIDs: [], resourceIDs: [grant, video])
    expect(
      .evaluate(
        claims: granted, config: config(["subscriptions_long_video_upload": .bool(true)])),
      text: 25_000, mebibytes: 1_024, seconds: 600, longPosts: true, longVideo: true)
    let textOnly = ComposeAccountClaims(claimIDs: [], resourceIDs: [grant])
    expect(
      .evaluate(claims: textOnly, config: config(["blue_longer_video_enabled": .bool(true)])),
      text: 25_000, mebibytes: 1_024, seconds: 600, longPosts: true, longVideo: true)
  }

  // MARK: Numbers

  @Test func theFirstUsableTextLengthWins() {
    let claims = ComposeAccountClaims(claimIDs: ["premium-plus"], resourceIDs: [])
    let weighted = "longform_notetweets_max_weighted_character_length"
    let legacy = "longform_notetweets_max_tweet_length"
    #expect(
      ComposeCapabilities.evaluate(
        claims: claims, config: config([weighted: .integer(12_000), legacy: .integer(20_000)])
      ).maximumTextLength == 12_000)
    #expect(
      ComposeCapabilities.evaluate(
        claims: claims, config: config([weighted: .bool(true), legacy: .integer(20_000)])
      ).maximumTextLength == 20_000)
    for unusable: JSONValue in [
      .number(.infinity), .number(.nan), .integer(0), .integer(-5), .number(-1), .string("9000"),
      .null,
    ] {
      #expect(
        ComposeCapabilities.evaluate(
          claims: claims, config: config([weighted: unusable, legacy: .integer(20_000)])
        ).maximumTextLength == 20_000)
    }
    // A fraction is truncated and never drops below one.
    #expect(
      ComposeCapabilities.evaluate(claims: claims, config: config([weighted: .number(0.4)]))
        .maximumTextLength == 1)
    #expect(
      ComposeCapabilities.evaluate(claims: claims, config: config([weighted: .number(999.9)]))
        .maximumTextLength == 999)
  }

  @Test func oversizedValuesStopAtTheirBounds() {
    let claims = ComposeAccountClaims(claimIDs: ["premium-plus"], resourceIDs: [])
    let values: [String: JSONValue] = [
      "longform_notetweets_max_weighted_character_length": .integer(10_000_000),
      "blue_longer_video_enabled": .bool(true),
      "media_async_upload_longer_video_max_video_size": .integer(Int64.max),
      "media_async_upload_longer_video_max_video_duration": .number(1e300),
    ]
    expect(
      .evaluate(claims: claims, config: config(values)), text: 25_000, mebibytes: 16_384,
      seconds: 14_400, longPosts: true, longVideo: true)
  }

  @Test func theOrdinaryBranchNeverReadsLongVideoNumbers() {
    let values: [String: JSONValue] = [
      "media_async_upload_longer_video_max_video_size": .integer(8_192),
      "media_async_upload_longer_video_max_video_duration": .integer(10_800),
    ]
    expect(
      .evaluate(claims: .none, config: config(values)), text: 280, mebibytes: 512, seconds: 140,
      longPosts: false, longVideo: false)
    var ordinary = values
    ordinary["media_async_upload_max_video_size"] = .integer(500)
    ordinary["media_async_upload_max_video_duration"] = .integer(1_200)
    expect(
      .evaluate(claims: .none, config: config(ordinary)), text: 280, mebibytes: 500,
      seconds: 1_200, longPosts: false, longVideo: false)
  }

  // MARK: Claims

  @Test func onlyThreePartTrueFeatureSwitchResourcesGrant() {
    let claims = ComposeAccountClaims(
      claimIDs: [],
      resourceIDs: [
        "client_feature_switch/subscriptions_longer_tweets/true",
        "client_feature_switch/blue_longer_tweets_enabled/false",
        "other_resource/longform_notetweets_composition_enabled/true",
        "client_feature_switch/longform_notetweets_composition_enabled/true/extra",
        "client_feature_switch//true", "client_feature_switch/subscriptions_long_video_upload",
        "client_feature_switch/subscriptions_long_video_upload/TRUE",
      ])
    #expect(claims.grants == ["subscriptions_longer_tweets"])
  }

  @Test func productsCompareTheirLastColonSegment() {
    let claims = ComposeAccountClaims(
      claimIDs: [
        "subscription:verified-organizations-prod-1-1", "premium-plus", "tier:x:rogue-one-prod-2",
        "subscription:", "subscription:premium-basic-trial",
      ], resourceIDs: [])
    #expect(
      claims.products == [
        "verified-organizations-prod-1-1", "premium-plus", "rogue-one-prod-2",
        "premium-basic-trial",
      ])
    let unknown = ComposeAccountClaims(claimIDs: ["premium-basic:other"], resourceIDs: [])
    #expect(!ComposeCapabilities.evaluate(claims: unknown, config: config()).allowsLongPosts)
  }

  // MARK: Configuration

  @Test func theAccountTableIsPreferredAndWrappedValuesAreUnwrapped() throws {
    let root: JSONValue = .object([
      "featureSwitch": .object([
        "user": .object([
          "config": .object([
            "media_async_upload_max_video_size": .object(["value": .integer(300)]),
            "blue_longer_video_enabled": .object(["value": .bool(false)]),
            "plain": .integer(7),
          ])
        ]),
        "defaultConfig": .object([
          "media_async_upload_max_video_size": .object(["value": .integer(999)])
        ]),
      ]),
      "config": .object(["media_async_upload_max_video_size": .integer(111)]),
    ])
    let parsed = try #require(ComposeFeatureConfig(settings: root))
    #expect(parsed.values["media_async_upload_max_video_size"] == .integer(300))
    #expect(parsed.values["blue_longer_video_enabled"] == .bool(false))
    #expect(parsed.values["plain"] == .integer(7))

    let topLevel = try #require(
      ComposeFeatureConfig(
        settings: .object([
          "config": .object([
            "media_async_upload_max_video_duration": .object(["value": .integer(90)])
          ])
        ])))
    #expect(topLevel.values["media_async_upload_max_video_duration"] == .integer(90))
  }

  @Test func anUnrecognizedConfigurationIsAFailureNotDefaults() {
    #expect(ComposeFeatureConfig(settings: .object([:])) == nil)
    #expect(ComposeFeatureConfig(settings: .object(["config": .array([])])) == nil)
    #expect(
      ComposeFeatureConfig(settings: .object(["featureSwitch": .object(["user": .null])])) == nil)
    #expect(ComposeFeatureConfig(settings: .string("config")) == nil)
    // A recognized table that lacks a number is not a failure: that number takes its default.
    let empty = ComposeFeatureConfig(settings: .object(["config": .object([:])]))
    #expect(empty != nil)
  }
}
