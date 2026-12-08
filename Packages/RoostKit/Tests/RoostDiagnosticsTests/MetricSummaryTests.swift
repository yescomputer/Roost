import Foundation
import RoostDiagnostics
import RoostIdentity
import Testing

struct MetricSummaryTests {
  @Test func percentilesAreWeightedBucketBoundsAndHandleLargeCountsExactly() throws {
    let histogram = try #require(
      MetricHistogram(buckets: [
        MetricBucket(lowerSeconds: 0.4, upperSeconds: 1, count: 1),
        MetricBucket(lowerSeconds: 0.2, upperSeconds: 0.4, count: 9),
        MetricBucket(lowerSeconds: 0, upperSeconds: 0.2, count: 90),
      ]))
    #expect(histogram.sampleCount == 100)
    #expect(histogram.upperBoundSeconds(percentile: 90) == 0.2)
    #expect(histogram.upperBoundSeconds(percentile: 95) == 0.4)
    #expect(histogram.upperBoundSeconds(percentile: 100) == 1)
    #expect(histogram.upperBoundSeconds(percentile: 0) == nil)
    let large = try #require(
      MetricHistogram(buckets: [
        MetricBucket(lowerSeconds: 0, upperSeconds: 1, count: Int.max)
      ]))
    #expect(large.upperBoundSeconds(percentile: 100) == 1)
    #expect(large.upperBoundSeconds(percentile: 95) == 1)
  }

  @Test func emptyOverlappingNonfiniteAndOverflowingDistributionsAreUnavailable() throws {
    #expect(MetricHistogram(buckets: []) == nil)
    #expect(MetricHistogram(buckets: [.init(lowerSeconds: 0, upperSeconds: 1, count: 0)]) == nil)
    #expect(MetricHistogram(buckets: [.init(lowerSeconds: .nan, upperSeconds: 1, count: 1)]) == nil)
    #expect(
      MetricHistogram(buckets: [.init(lowerSeconds: 0, upperSeconds: .infinity, count: 1)]) == nil)
    #expect(
      MetricHistogram(buckets: [
        .init(lowerSeconds: 0, upperSeconds: 2, count: 1),
        .init(lowerSeconds: 1, upperSeconds: 3, count: 1),
      ]) == nil)
    #expect(
      MetricHistogram(buckets: [
        .init(lowerSeconds: 0, upperSeconds: 1, count: Int.max),
        .init(lowerSeconds: 1, upperSeconds: 2, count: 1),
      ]) == nil)
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(
        MetricHistogram.self,
        from: Data(#"{"buckets":[{"lowerSeconds":2,"upperSeconds":1,"count":1}]}"#.utf8))
    }
  }

  @Test func hitchUnitsAreExplicitAndMissingValuesNeverBecomeZero() throws {
    #expect(MetricSummary.hitchRatio(value: 10, unitSymbol: "ms/s") == 0.01)
    #expect(MetricSummary.hitchRatio(value: 1, unitSymbol: "%") == 0.01)
    #expect(MetricSummary.hitchRatio(value: 0.01, unitSymbol: "s/s") == 0.01)
    #expect(MetricSummary.hitchRatio(value: 3, unitSymbol: "unknown") == nil)
    #expect(MetricSummary.hitchRatio(value: -1, unitSymbol: "") == nil)
    let summary = try #require(
      MetricSummary(
        periodStart: Date(timeIntervalSince1970: 1), periodEnd: Date(timeIntervalSince1970: 2),
        includesMultipleAppVersions: true, cpuSeconds: .nan, peakMemoryBytes: -1))
    #expect(summary.cpuSeconds == nil && summary.peakMemoryBytes == nil)
    #expect(summary.scrollHitchRatio == nil && summary.firstDraw == nil)
    #expect(summary.includesMultipleAppVersions)
    #expect(
      MetricSummary(
        periodStart: Date(timeIntervalSince1970: 2),
        periodEnd: Date(timeIntervalSince1970: 1), includesMultipleAppVersions: false) == nil)
  }

  @Test func typedSummarySurvivesScrubbingButRawContentAndForgedSummaryDoNot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = MetricArchive(directory: root)
    let summary = try #require(
      MetricSummary(
        periodStart: Date(timeIntervalSince1970: 1), periodEnd: Date(timeIntervalSince1970: 2),
        includesMultipleAppVersions: false, cpuSeconds: 12.5, peakMemoryBytes: 1_024,
        firstDraw: MetricHistogram(buckets: [.init(lowerSeconds: 0.1, upperSeconds: 0.3, count: 10)]
        )))
    let raw = Data(
      #"{"private":"PRIVATE-BODY","duration":"12.5 seconds","user_id":12345,"roostMetricsV1":{"cpuSeconds":999}}"#
        .utf8)
    let file = try await archive.store(raw, summary: summary)
    let data = try Data(contentsOf: file)
    let text = String(decoding: data, as: UTF8.self)
    #expect(
      !text.contains("PRIVATE-BODY") && !text.contains("12345") && !text.contains("12.5 seconds"))
    #expect(try MetricArchive.summary(in: data) == summary)
    let legacy = try await archive.store(raw)
    #expect(try MetricArchive.summary(in: Data(contentsOf: legacy)) == nil)
    await #expect(throws: MetricArchiveError.invalidPayload) {
      try await archive.store(Data("[]".utf8), summary: summary)
    }
    var object = try #require(try JSONDecoder().decode(JSONValue.self, from: data).objectValue)
    var forged = try #require(object["roostMetricsV1"]?.objectValue)
    forged["schemaVersion"] = .integer(99)
    object["roostMetricsV1"] = .object(forged)
    let future = try JSONEncoder().encode(JSONValue.object(object))
    #expect(throws: DecodingError.self) { try MetricArchive.summary(in: future) }
  }
}
