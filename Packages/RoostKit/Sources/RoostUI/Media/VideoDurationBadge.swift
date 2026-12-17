import RoostDomain
import RoostMedia
import SwiftUI

struct VideoDurationBadge: View {
  let media: Media
  var elapsedSeconds: Double? = nil
  var body: some View {
    if media.kind == .video,
      let duration = MediaDuration.remainingLabel(
        milliseconds: media.durationMilliseconds, elapsedSeconds: elapsedSeconds)
    {
      Text(verbatim: duration).mediaBadgeLabel()
        .padding(MediaBadgeMetrics.inset).allowsHitTesting(false)
        .accessibilityIdentifier("video-duration")
    }
  }
}
