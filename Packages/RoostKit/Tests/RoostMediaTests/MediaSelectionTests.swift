import Foundation
import RoostDomain
import RoostProtocol
import Testing

@testable import RoostMedia

struct MediaSelectionTests {
  private func url(_ value: String) throws -> URL { try #require(URL(string: value)) }
  private func video(
    _ path: String, mime: String? = nil, bitrate: Int? = nil, width: Int? = nil, height: Int? = nil
  ) throws -> VideoCandidate {
    VideoCandidate(
      variant: MediaVariant(url: try url(path), contentType: mime, bitrate: bitrate), width: width,
      height: height)
  }

  @Test func displayDimensionRoundsUpToStepsWithinTheLimit() {
    #expect(ImageRequest.displayDimension(1) == 128)
    #expect(ImageRequest.displayDimension(1284) == 1408)
    #expect(ImageRequest.displayDimension(1320) == 1408)
    #expect(ImageRequest.displayDimension(1408) == 1408)
    #expect(ImageRequest.displayDimension(1200, limit: 2048) == 1280)
    #expect(ImageRequest.displayDimension(3000, limit: 2048) == 2048)
    #expect(ImageRequest.displayDimension(.greatestFiniteMagnitude) == 4096)
    for invalid: CGFloat in [0, -5, .nan, .infinity] {
      #expect(ImageRequest.displayDimension(invalid) == 1)
    }
  }

  @Test func playbackQualityChoosesExistingFilesButDoesNotChangeDownloads() throws {
    let high = try video(
      "https://video.twimg.com/ext/vid/1920x1080/high.mp4", mime: "video/mp4", bitrate: 6_000_000)
    let low = try video(
      "https://video.twimg.com/ext/vid/640x360/low.mp4", mime: "video/mp4", bitrate: 500_000)
    let candidates = [high, low]
    #expect(
      VideoPlanner.playback(candidates, kind: .video, quality: .high)?.url == high.variant.url)
    #expect(
      VideoPlanner.playback(candidates, kind: .video, quality: .standard)?.url == low.variant.url)
    #expect(VideoPlanner.playback(candidates, kind: .video, quality: .low)?.url == low.variant.url)
    #expect(VideoPlanner.playback([high], kind: .video, quality: .low)?.url == high.variant.url)
    #expect(
      VideoPlanner.download(candidates, kind: .video)
        == .file(url: high.variant.url, container: .mp4, semanticKind: .video))
    let hls = try video("https://video.twimg.com/stream.m3u8")
    let plan = try #require(VideoPlanner.playback([hls, high], kind: .video, quality: .low))
    #expect(
      plan.container == .hls && plan.preferredShortEdge == 360
        && plan.preferredPeakBitRate == 500_000)
  }

  @Test func test_MEDIA_03_pbsParametersAndLegacySuffixUseSeparateSyntax() throws {
    let modern = try ImageVariantResolver.resolve(
      url("https://pbs.twimg.com/media/fixture_AB?format=jpg&name=small"))
    let legacy = try ImageVariantResolver.resolve(
      url("https://pbs.twimg.com/media/fixture_AB.jpg:small"))
    #expect(modern.family == .pbsParameters)
    #expect(legacy.family == .pbsSuffix)
    #expect(modern.identity == legacy.identity)
    #expect(
      modern.candidate(for: .original)?.url.absoluteString
        == "https://pbs.twimg.com/media/fixture_AB?format=jpg&name=orig")
    #expect(
      legacy.candidate(for: .original)?.url.absoluteString
        == "https://pbs.twimg.com/media/fixture_AB.jpg:orig")
    #expect(modern.candidate(for: .small)?.quality == .small)
    let noName = try ImageVariantResolver.resolve(
      url("https://pbs.twimg.com/media/fixture_AB?format=png"))
    #expect(
      noName.candidate(for: .medium)?.url.absoluteString
        == "https://pbs.twimg.com/media/fixture_AB?format=png&name=medium")
    let noSuffix = try ImageVariantResolver.resolve(
      url("https://pbs.twimg.com/media/fixture_AB.webp"))
    #expect(noSuffix.candidate(for: .large)?.url.absoluteString.hasSuffix(".webp:large") == true)
  }

  @Test func profileBannerBaseUsesOfficialSizesAndOpaqueInputsStayExact() throws {
    let base = "https://pbs.twimg.com/profile_banners/12345/67890"
    for input in [base, base + "/"] {
      let resource = try ImageVariantResolver.resolve(url(input))
      #expect(resource.family == .profileBanner)
      #expect(resource.identity == base)
      #expect(resource.candidate(for: .small)?.url.absoluteString == base + "/300x100")
      #expect(resource.candidate(for: .medium)?.url.absoluteString == base + "/600x200")
      #expect(resource.candidate(for: .large)?.url.absoluteString == base + "/1080x360")
      #expect(resource.candidate(for: .original)?.url.absoluteString == base + "/1500x500")
      #expect(resource.candidate(for: .original)?.maximumDimensionHint == 1500)
    }
    for value in [
      base + "/1500x500", base + "?sig=synthetic%2F%2B", base + "?", base + "#fragment",
      "https://pbs.twimg.com/profile_banners/12345", base + "/extra/path",
      "https://pbs.twimg.com/profile_banners/12345/not-a-timestamp",
      "https://pbs.twimg.com/profile_banners/12345/6%2F7890",
      "https://pbs.twimg.com.evil.invalid/profile_banners/12345/67890",
      "https://pbs.twimg.com:444/profile_banners/12345/67890",
    ] {
      let original = try url(value)
      let resource = try ImageVariantResolver.resolve(original)
      #expect(resource.family == .opaque)
      #expect(resource.candidate(for: .original)?.url == original)
    }
  }

  @Test func test_MEDIA_03_directMessageUsesOnlySuppliedSizesAndPreservesSignedURLs() throws {
    let small = try url(
      "https://dm.example.invalid/resource?size=680&signature=synthetic-small%2Fvalue")
    let large = try url(
      "https://dm.example.invalid/resource?size=2048&signature=synthetic-large%2Bvalue")
    let resource = try ImageVariantResolver.directMessage(
      resourceID: "fixture", variants: [.size680: small, .size2048: large])
    #expect(resource.family == .directMessage)
    #expect(resource.candidates.count == 2)
    #expect(resource.candidate(for: .small)?.url == small)
    #expect(resource.candidate(for: .original)?.url == large)
    #expect(resource.candidate(for: .original)?.quality == .large)
    #expect(resource.candidate(for: .original)?.maximumDimensionHint == 2048)
    #expect(throws: MediaSelectionError.self) {
      try ImageVariantResolver.directMessage(resourceID: "fixture", variants: [:])
    }
  }

  @Test func test_MEDIA_03_unknownFamiliesAndSignatureQueriesRemainByteExact() throws {
    let values = [
      "https://images.example.invalid/a.jpg?name=small&sig=synthetic%2F%2B%3D",
      "https://pbs.twimg.com/media/fixture.jpg?sig=synthetic&name=small",
      "https://pbs.twimg.com/media/fixture?format=jpg&format=png&name=small",
      "https://pbs.twimg.com/media/fixture?format=jpg&name=unrecognized",
      "https://pbs.twimg.com/profile_images/fixture_small.jpg",
      "https://pbs.twimg.com.evil.invalid/media/fixture.jpg:small",
      "https://pbs.twimg.com/media/",
      "https://pbs.twimg.com/media/folder%2Ffixture.jpg:small",
    ]
    for value in values {
      let original = try url(value)
      let resource = try ImageVariantResolver.resolve(original)
      #expect(resource.family == .opaque)
      #expect(resource.candidates.count == 1)
      #expect(resource.candidate(for: .original)?.url.absoluteString == original.absoluteString)
      #expect(resource.candidate(for: .original)?.quality == nil)
    }
    #expect(throws: MediaSelectionError.self) {
      try ImageVariantResolver.resolve(url("http://pbs.twimg.com/media/a.jpg"))
    }
    #expect(throws: MediaSelectionError.self) {
      try ImageVariantResolver.resolve(url("https://user:secret@example.invalid/a.jpg"))
    }
  }

  @Test func test_SETTINGS_03_autoReevaluatesEnvironmentButExplicitDoesNot() {
    let wifi = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    let cellular = MediaEnvironment(isExpensive: true, isConstrained: false, isLowPower: false)
    let constrained = MediaEnvironment(isExpensive: false, isConstrained: true, isLowPower: false)
    #expect(ImageQualityPreference.auto.resolved(environment: wifi) == .large)
    #expect(ImageQualityPreference.auto.resolved(environment: cellular) == .medium)
    #expect(ImageQualityPreference.auto.resolved(environment: constrained) == .small)
    for environment in [wifi, cellular, constrained] {
      #expect(
        ImageQualityPreference.explicit(.original).resolved(environment: environment) == .original)
    }
  }

  @Test func test_MEDIA_01_downloadPrefersMP4AndCanExportHLS() throws {
    let hls = try video(
      "https://video.example.invalid/adaptive.m3u8", mime: "application/vnd.apple.mpegurl")
    let low = try video(
      "https://video.example.invalid/low.mp4", mime: "video/mp4", bitrate: 256_000)
    let high = try video(
      "https://video.example.invalid/high.mp4", mime: "video/mp4", bitrate: 2_000_000)
    #expect(VideoPlanner.playback([hls], kind: .video)?.container == .hls)
    #expect(
      VideoPlanner.download([hls], kind: .video)
        == .file(url: hls.variant.url, container: .hls, semanticKind: .video))
    #expect(VideoPlanner.playback([low, high, hls], kind: .video)?.url == hls.variant.url)
    #expect(
      VideoPlanner.download([low, high, hls], kind: .video)
        == .file(url: high.variant.url, container: .mp4, semanticKind: .video))
    let disguised = try video("https://video.example.invalid/playlist.m3u8", mime: "video/mp4")
    let dash = try video("https://video.example.invalid/manifest.mpd", mime: "application/dash+xml")
    #expect(
      VideoPlanner.download([disguised, dash], kind: .video)
        == .file(url: disguised.variant.url, container: .hls, semanticKind: .video))
    #expect(VideoPlanner.playback([dash], kind: .video) == nil)
  }

  @Test func test_MEDIA_02_shortEdgeIsOrientationIndependentAndBitrateFallbackIsStable() throws {
    let horizontal = try video(
      "https://video.example.invalid/h.mp4", mime: "video/mp4", bitrate: 1_000_000, width: 1280,
      height: 720)
    let vertical = try video(
      "https://video.example.invalid/v.mp4", mime: "video/mp4", bitrate: 1_000_000, width: 720,
      height: 1280)
    #expect(QualityEstimate(candidate: horizontal).shortEdge == 720)
    #expect(QualityEstimate(candidate: vertical).shortEdge == 720)
    let inferred = try video(
      "https://video.twimg.com/ext_tw_video/fixture/pu/vid/avc1/720x1280/clip.mp4")
    #expect(QualityEstimate(candidate: inferred).evidence == .trustedURL)
    #expect(QualityEstimate(candidate: inferred).shortEdge == 720)
    let unknownHost = try video(
      "https://video.example.invalid/vid/720x1280/clip.mp4", bitrate: 500_000)
    #expect(QualityEstimate(candidate: unknownHost).evidence == .bitrate)
    #expect(QualityEstimate(candidate: unknownHost).shortEdge == nil)
    let low = try video("https://video.example.invalid/low.mp4", bitrate: 100)
    let high = try video("https://video.example.invalid/high.mp4", bitrate: 200)
    #expect(
      VideoPlanner.sorted([low, high]).map(\.variant.url) == [high.variant.url, low.variant.url])
    #expect(
      VideoPlanner.sorted([high, low]).map(\.variant.url) == [high.variant.url, low.variant.url])
  }

  @Test func test_MEDIA_05_gifSemanticsRemainAnimatedWithMP4Transport() throws {
    let mp4 = try video("https://video.example.invalid/animation.mp4", mime: "video/mp4")
    let plan = try #require(VideoPlanner.playback([mp4], kind: .animatedGIF))
    #expect(plan.loops)
    #expect(plan.startsMuted)
    #expect(plan.container == .mp4)
    #expect(
      VideoPlanner.download([mp4], kind: .animatedGIF)
        == .file(url: mp4.variant.url, container: .mp4, semanticKind: .animatedGIF))
    #expect(VideoPlanner.playback([mp4], kind: .image) == nil)
    #expect(VideoPlanner.download([mp4], kind: .image) == .unavailable(.unsupportedMedia))
    let unsafe = try video("http://video.example.invalid/a.mp4", mime: "video/mp4")
    #expect(VideoPlanner.playback([unsafe], kind: .video) == nil)
    #expect(VideoPlanner.download([unsafe], kind: .video) == .unavailable(.noDirectVideo))
  }
  @Test func imageTaskIdentityTracksEffectiveQualityInsteadOfIrrelevantEnvironmentChanges() throws {
    let resource = try ImageVariantResolver.resolve(
      url("https://pbs.twimg.com/media/fixture?format=jpg"))
    let wifi = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    let lowData = MediaEnvironment(isExpensive: false, isConstrained: true, isLowPower: false)
    let explicitA = ImageRequest(
      resource: resource, preference: .explicit(.original), environment: wifi, maximumDimension: 100
    )
    let explicitB = ImageRequest(
      resource: resource, preference: .explicit(.original), environment: lowData,
      maximumDimension: 100)
    #expect(explicitA.identity == explicitB.identity)
    let autoA = ImageRequest(resource: resource, environment: wifi, maximumDimension: 100)
    let autoB = ImageRequest(resource: resource, environment: lowData, maximumDimension: 100)
    #expect(autoA.identity != autoB.identity)
  }

  @Test func variantCacheMemoizesDistinctURLsEvictsBeyondLimitAndDoesNotCacheFailures() throws {
    let cache = ImageVariantCache(limit: 2)
    var computeCounts: [URL: Int] = [:]
    let compute: (URL) throws -> ImageResource = { target in
      computeCounts[target, default: 0] += 1
      return try ImageVariantResolver.resolveUncached(target)
    }

    let first = try url("https://pbs.twimg.com/media/cache_a?format=jpg&name=small")
    let second = try url("https://pbs.twimg.com/media/cache_b.png:medium")
    let third = try url("https://pbs.twimg.com/profile_banners/12345/67890")
    let invalid = try url("http://pbs.twimg.com/media/insecure.jpg")

    let firstA = try cache.resolve(first, using: compute)
    let firstB = try cache.resolve(first, using: compute)
    let firstC = try cache.resolve(first, using: compute)
    #expect(firstA == firstB && firstB == firstC)
    #expect(computeCounts[first] == 1)

    let secondA = try cache.resolve(second, using: compute)
    let secondB = try cache.resolve(second, using: compute)
    #expect(secondA == secondB)
    #expect(secondA != firstA)
    #expect(computeCounts[second] == 1)
    #expect(computeCounts[first] == 1)

    // Failures throw every time and are never stored.
    #expect(throws: MediaSelectionError.self) { try cache.resolve(invalid, using: compute) }
    #expect(throws: MediaSelectionError.self) { try cache.resolve(invalid, using: compute) }
    #expect(computeCounts[invalid] == 2)

    // Exceeding capacity evicts cleanly and still returns exact results.
    let thirdA = try cache.resolve(third, using: compute)
    let thirdB = try cache.resolve(third, using: compute)
    #expect(thirdA == thirdB && thirdA.family == .profileBanner)
    #expect(computeCounts[third] == 1)
    let firstAfterEviction = try cache.resolve(first, using: compute)
    #expect(firstAfterEviction == firstA)
    #expect(computeCounts[first] == 2)

    // Public resolver matches uncached resolution across families.
    for sample in [first, second, third] {
      #expect(
        try ImageVariantResolver.resolve(sample) == ImageVariantResolver.resolveUncached(sample))
    }
  }

}
