import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostLive

/// The account's feature configuration comes from the home page Roost already reads
/// (`X-WEB-03`): its `featureSwitch.user.config`, never the defaults beside it.
struct HomeDocumentFeatureConfigTests {
  @Test func theAccountsTableIsReadFromTheInitialState() throws {
    let page =
      #"<html><body><script>window.__INITIAL_STATE__={"featureSwitch":{"defaultConfig":{"media_async_upload_max_video_size":{"value":999}},"user":{"config":{"media_async_upload_max_video_size":{"value":512},"media_async_upload_max_video_duration":{"value":1200},"blue_longer_video_enabled":{"value":false},"note":{"value":"braces { } and \"quotes\""}}}},"session":{"user_id":"900002"}};window.__META_DATA__={};</script></body></html>"#
    let config = try #require(WebClientDocument.featureConfig(in: page))
    #expect(config.values["media_async_upload_max_video_size"] == .integer(512))
    #expect(config.values["blue_longer_video_enabled"] == .bool(false))
    let limits = ComposeCapabilities.evaluate(claims: .none, config: config)
    #expect(limits.maximumVideoBytes == 536_870_912)
    #expect(limits.maximumVideoDuration == .seconds(1_200))
    #expect(WebClientDocument.sessionUserID(in: page) == "900002")
  }

  @Test func aPageWithOnlyDefaultsOrNoStateIsNotRecognized() throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "home-signed-in", withExtension: "json", subdirectory: "Fixtures/X-WEB-03"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let page = try #require(fixture.at(["payload", "document"])?.stringValue)
    #expect(WebClientDocument.sessionUserID(in: page) == "900002")
    #expect(WebClientDocument.featureConfig(in: page) == nil)
    #expect(WebClientDocument.featureConfig(in: "<html></html>") == nil)
  }
}
