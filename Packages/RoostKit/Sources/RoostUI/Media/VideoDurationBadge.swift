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
      Text(verbatim: duration).font(.caption.monospacedDigit())
        .padding(.horizontal, 6).padding(.vertical, 4)
        .mediaBadge(in: RoundedRectangle(cornerRadius: ReadingStyle.badgeRadius))
        .padding(6).allowsHitTesting(false)
        .accessibilityIdentifier("video-duration")
    }
  }
}
