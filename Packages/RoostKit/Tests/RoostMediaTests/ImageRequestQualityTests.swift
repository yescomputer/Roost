import Foundation
import RoostDomain
import RoostMedia
import Testing

/// Automatic quality asks for no more pixels than are drawn; a chosen quality is kept.
struct ImageRequestQualityTests {
  private let wifi = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false, connection: .wifi)

  private func quality(
    _ url: String, dimension: Int, preference: ImageQualityPreference = .auto,
    environment: MediaEnvironment? = nil
  ) throws -> ImageQuality {
    ImageRequest(
      resource: try ImageVariantResolver.resolve(#require(URL(string: url))),
      preference: preference, environment: environment ?? wifi, maximumDimension: dimension
    ).quality
  }

  @Test func timelinePicturesTakeTheMediumCopyAndTheViewerTheLargeOne() throws {
    let photo = "https://pbs.twimg.com/media/SYNTHETIC1?format=jpg&name=orig"
    #expect(try quality(photo, dimension: 1_152) == .medium)
    #expect(try quality(photo, dimension: 1_280) == .large)
    #expect(try quality(photo, dimension: 2_868) == .large)
    #expect(try quality(photo, dimension: 1_152, preference: .explicit(.large)) == .large)
    let slow = MediaEnvironment(isExpensive: false, isConstrained: true, isLowPower: false)
    #expect(try quality(photo, dimension: 1_152, environment: slow) == .small)
  }

  /// A banner's medium copy is only 600 pixels wide.
  @Test func bannersKeepTheirSize() throws {
    #expect(
      try quality("https://pbs.twimg.com/profile_banners/900002/1700000000", dimension: 1_152)
        == .large)
  }
}
