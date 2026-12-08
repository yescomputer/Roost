public import Foundation

/// Histogram boundaries are seconds, not interpolated timings for individual launches.
public struct MetricBucket: Codable, Sendable, Equatable {
  public let lowerSeconds: Double
  public let upperSeconds: Double
  public let count: Int
  public init(lowerSeconds: Double, upperSeconds: Double, count: Int) {
    self.lowerSeconds = lowerSeconds
    self.upperSeconds = upperSeconds
    self.count = count
  }
}

public struct MetricHistogram: Codable, Sendable, Equatable {
  public let buckets: [MetricBucket]
  public var sampleCount: Int { buckets.reduce(0) { $0 + $1.count } }

  public init?(buckets: [MetricBucket]) {
    guard !buckets.isEmpty, buckets.count <= 10_000,
      buckets.allSatisfy({
        $0.lowerSeconds.isFinite && $0.upperSeconds.isFinite && $0.lowerSeconds >= 0
          && $0.upperSeconds > $0.lowerSeconds && $0.count >= 0
      })
    else { return nil }
    let sorted = buckets.sorted { $0.lowerSeconds < $1.lowerSeconds }
    var end = 0.0
    var count = 0
    for bucket in sorted {
      guard bucket.lowerSeconds >= end else { return nil }
      let sum = count.addingReportingOverflow(bucket.count)
      guard !sum.overflow else { return nil }
      count = sum.partialValue
      end = bucket.upperSeconds
    }
    guard count > 0 else { return nil }
    self.buckets = sorted
  }

  /// An upper bound for the percentile's bucket, never a fabricated exact percentile.
  public func upperBoundSeconds(percentile: Int) -> Double? {
    guard (1...100).contains(percentile) else { return nil }
    let count = sampleCount
    // Exact ceiling without overflowing count * percentile or rounding large sample counts.
    let rank = (count / 100) * percentile + ((count % 100) * percentile + 99) / 100
    var cumulative = 0
    for bucket in buckets {
      cumulative += bucket.count
      if cumulative >= rank { return bucket.upperSeconds }
    }
    return nil
  }

  private enum CodingKeys: String, CodingKey { case buckets }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    guard let valid = Self(buckets: try values.decode([MetricBucket].self, forKey: .buckets)) else {
      throw DecodingError.dataCorruptedError(
        forKey: .buckets, in: values, debugDescription: "Invalid metric histogram")
    }
    self = valid
  }
}

/// Values extracted from MetricKit's typed measurements before its JSON strings are scrubbed.
/// This schema contains only numbers and booleans, never application content or identifiers.
public struct MetricSummary: Codable, Sendable, Equatable {
  public let schemaVersion: Int
  public let periodStart: Double
  public let periodEnd: Double
  public let includesMultipleAppVersions: Bool
  public let cpuSeconds: Double?
  public let peakMemoryBytes: Double?
  public let scrollHitchRatio: Double?
  public let firstDraw: MetricHistogram?
  public let resume: MetricHistogram?

  public init?(
    periodStart: Date, periodEnd: Date, includesMultipleAppVersions: Bool,
    cpuSeconds: Double? = nil, peakMemoryBytes: Double? = nil, scrollHitchRatio: Double? = nil,
    firstDraw: MetricHistogram? = nil, resume: MetricHistogram? = nil
  ) {
    let start = periodStart.timeIntervalSince1970
    let end = periodEnd.timeIntervalSince1970
    guard start.isFinite, end.isFinite, end >= start else { return nil }
    schemaVersion = 1
    self.periodStart = start
    self.periodEnd = end
    self.includesMultipleAppVersions = includesMultipleAppVersions
    self.cpuSeconds = Self.nonnegative(cpuSeconds)
    self.peakMemoryBytes = Self.nonnegative(peakMemoryBytes)
    self.scrollHitchRatio = Self.nonnegative(scrollHitchRatio)
    self.firstDraw = firstDraw
    self.resume = resume
  }

  /// Unknown units remain unavailable; they cannot silently be treated as a percentage.
  public static func hitchRatio(value: Double, unitSymbol: String) -> Double? {
    guard let value = nonnegative(value) else { return nil }
    switch unitSymbol {
    case "", "s/s": return value
    case "ms/s": return value / 1_000
    case "%": return value / 100
    default: return nil
    }
  }

  private static func nonnegative(_ value: Double?) -> Double? {
    value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
  }

  private enum CodingKeys: String, CodingKey {
    case schemaVersion, periodStart, periodEnd, includesMultipleAppVersions
    case cpuSeconds, peakMemoryBytes, scrollHitchRatio, firstDraw, resume
  }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    guard try values.decode(Int.self, forKey: .schemaVersion) == 1,
      let valid = Self(
        periodStart: Date(
          timeIntervalSince1970: try values.decode(Double.self, forKey: .periodStart)),
        periodEnd: Date(timeIntervalSince1970: try values.decode(Double.self, forKey: .periodEnd)),
        includesMultipleAppVersions: try values.decode(
          Bool.self, forKey: .includesMultipleAppVersions),
        cpuSeconds: try values.decodeIfPresent(Double.self, forKey: .cpuSeconds),
        peakMemoryBytes: try values.decodeIfPresent(Double.self, forKey: .peakMemoryBytes),
        scrollHitchRatio: try values.decodeIfPresent(Double.self, forKey: .scrollHitchRatio),
        firstDraw: try values.decodeIfPresent(MetricHistogram.self, forKey: .firstDraw),
        resume: try values.decodeIfPresent(MetricHistogram.self, forKey: .resume))
    else {
      throw DecodingError.dataCorruptedError(
        forKey: .schemaVersion, in: values,
        debugDescription: "Unsupported or invalid metric summary")
    }
    self = valid
  }
}
