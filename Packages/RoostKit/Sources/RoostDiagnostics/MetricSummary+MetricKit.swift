#if os(iOS)
  import Foundation
  import MetricKit

  extension MetricSummary {
    /// Read the non-Sendable payload synchronously in its callback. Only the resulting value
    /// and scrubbed JSON cross to the archive actor.
    init?(_ payload: MXMetricPayload) {
      let hitch = payload.animationMetrics?.scrollHitchTimeRatio
      self.init(
        periodStart: payload.timeStampBegin, periodEnd: payload.timeStampEnd,
        includesMultipleAppVersions: payload.includesMultipleApplicationVersions,
        cpuSeconds: payload.cpuMetrics?.cumulativeCPUTime.converted(to: .seconds).value,
        peakMemoryBytes: payload.memoryMetrics?.peakMemoryUsage.converted(to: .bytes).value,
        scrollHitchRatio: hitch.flatMap {
          Self.hitchRatio(value: $0.value, unitSymbol: $0.unit.symbol)
        },
        firstDraw: Self.histogram(payload.applicationLaunchMetrics?.histogrammedTimeToFirstDraw),
        resume: Self.histogram(payload.applicationLaunchMetrics?.histogrammedApplicationResumeTime))
    }

    private static func histogram(_ histogram: MXHistogram<UnitDuration>?) -> MetricHistogram? {
      guard let histogram else { return nil }
      var buckets: [MetricBucket] = []
      let enumerator = histogram.bucketEnumerator
      while let object = enumerator.nextObject() {
        guard let bucket = object as? MXHistogramBucket<UnitDuration>, buckets.count < 10_000 else {
          return nil
        }
        buckets.append(
          MetricBucket(
            lowerSeconds: bucket.bucketStart.converted(to: .seconds).value,
            upperSeconds: bucket.bucketEnd.converted(to: .seconds).value, count: bucket.bucketCount)
        )
      }
      return MetricHistogram(buckets: buckets)
    }
  }
#endif
