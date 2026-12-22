import Foundation
import RoostDomain

enum VideoTrimBounds {
  static func minimumSelection(duration: Double) -> Double {
    min(0.1, max(0, duration) / 2)
  }

  static func startRange(duration: Double) -> ClosedRange<Double> {
    0...max(0, duration - minimumSelection(duration: duration))
  }

  static func clampStart(_ start: Double, duration: Double) -> Double {
    let range = startRange(duration: duration)
    return min(max(range.lowerBound, start), range.upperBound)
  }

  static func endRange(start: Double, duration: Double) -> ClosedRange<Double> {
    let safeDuration = max(0, duration)
    let clampedStart = clampStart(start, duration: safeDuration)
    let upper = min(safeDuration, clampedStart + 140)
    let lower = min(upper, clampedStart + minimumSelection(duration: safeDuration))
    return lower...upper
  }

  static func quantize(start: Double, end: Double, duration: Double) -> MediaVideoTrim {
    let safeDuration = max(0, duration)
    let clampedStart = clampStart(start, duration: safeDuration)
    let bounds = endRange(start: clampedStart, duration: safeDuration)
    let clampedEnd = min(bounds.upperBound, max(bounds.lowerBound, end))
    let startTicks = Int64(floor(clampedStart * 600))
    let maxEndTicks = Int64(floor(safeDuration * 600 + 0.000_000_1))
    let endTicks = min(
      maxEndTicks, max(startTicks + 1, Int64(floor(clampedEnd * 600 + 0.000_000_1))))
    return MediaVideoTrim(
      start: MediaEditTime(value: startTicks, timescale: 600),
      end: MediaEditTime(value: endTicks, timescale: 600))
  }
}

#if canImport(UIKit)
  import AVFoundation
  import AVKit
  import CoreGraphics
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Only selection parameters survive this sheet. Cancel releases playback and temporary
  /// work; Apply checks the selection against the original before the composer accepts it.
  struct MediaEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let model: ComposerModel
    let request: ComposerMediaEditRequest
    @State private var source: ComposerMediaEditSource?
    @State private var previews = DecodedPreviewImage()
    @State private var player: AVPlayer?
    /// The video's displayed width over its height, once its track is read.
    @State private var videoAspect: CGFloat?
    @State private var scrubber = VideoFrameScrubber()
    @State private var audioLease: (any GalleryAudioLease)?
    @State private var left = 0.0
    @State private var top = 0.0
    @State private var right = 1.0
    @State private var bottom = 1.0
    @State private var aspect = PhotoCropAspect.free
    /// Clockwise quarter turns, 0 to 3; the crop is a part of the picture as turned.
    @State private var quarterTurns = 0
    @State private var start = 0.0
    @State private var end = 0.0
    @State private var applying = false
    @State private var failed = false
    @State private var confirmingDiscard = false
    /// The crop, turn and trim as loaded; a different selection asks before closing.
    @State private var initialEdit: [Double]?
    private var editValues: [Double] {
      [left, top, right, bottom, Double(quarterTurns), start, end]
    }
    private var hasChanges: Bool { initialEdit.map { $0 != editValues } ?? false }
    @State private var applyTask: Task<Void, Never>?

    private var isVideo: Bool { request.attachment.contentType?.hasPrefix("video/") == true }

    var body: some View {
      NavigationStack {
        ScrollView {
          VStack(alignment: .leading, spacing: ReadingStyle.groupGap) {
            switch source {
            case .photo(let photo): photoControls(photo)
            case .video(let video): videoControls(video)
            case nil:
              if !failed { InlineState(loading: Text("Loading media…")) }
            }
            Text("The original is kept. Edits can be undone after saving or reopening the draft.")
              .font(.footnote).foregroundStyle(.secondary)
            if applying {
              StatusRow(working: Text("Preparing edited media…")).accessibilityIdentifier(
                "media-edit-preparing")
            }
            if failed {
              StatusRow(
                tone: .failure,
                Text(
                  "This media could not be edited. The original and your previous selection are still available."
                )
              )
              .accessibilityIdentifier("media-edit-failed")
            }
          }.padding(ReadingStyle.pageInset).frame(maxWidth: ReadingStyle.readingWidth)
            .frame(maxWidth: .infinity)
        }.accessibilityIdentifier("media-edit-scroll")
          .navigationTitle(
            isVideo ? String(localized: "Trim video") : String(localized: "Crop photo")
          )
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              ModalCloseButton {
                if hasChanges {
                  confirmingDiscard = true
                } else {
                  cancel()
                  dismiss()
                }
              }.accessibilityIdentifier("media-edit-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
              ModalConfirmButton("Apply") { apply() }
                .disabled(source == nil || applying || selection == nil)
                .accessibilityIdentifier("media-edit-apply")
            }
          }
      }
      .interactiveDismissDisabled(applying || hasChanges)
      .alert("Discard changes?", isPresented: $confirmingDiscard) {
        Button("Discard changes", role: .destructive) {
          cancel()
          dismiss()
        }
        Button("Keep editing", role: .cancel) {}
      }
      .task { await load() }
      .onDisappear { cancel() }
      .onChange(of: scenePhase) { if scenePhase != .active { player?.pause() } }
    }

    @ViewBuilder private func photoControls(_ photo: PhotoEditSource) -> some View {
      let shownSize =
        quarterTurns % 2 == 1
        ? CGSize(width: photo.height, height: photo.width)
        : CGSize(width: photo.width, height: photo.height)
      if let image = previews.image(for: photo, quarterTurns: quarterTurns) {
        PhotoCropCanvas(
          image: image, sourceSize: shownSize,
          aspect: aspect, selection: cropSelection
        ).disabled(applying)
      }
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        ReadingMenu {
          Picker(
            "Aspect ratio",
            selection: Binding(
              get: { aspect },
              set: { next in
                if let rect = PhotoCropGeometry(source: shownSize)
                  .preset(next, within: cropSelection.wrappedValue)
                {
                  cropSelection.wrappedValue = rect
                  aspect = next
                }
              })
          ) {
            ForEach(PhotoCropAspect.allCases.filter { $0 != .banner }, id: \.self) { option in
              Text(verbatim: option.title).tag(option)
            }
          }
        } label: {
          MenuPickerLabel {
            Text("Aspect ratio")
          } value: {
            Text(verbatim: aspect.title)
          }
        }.accessibilityIdentifier("media-edit-aspect")
        Text("Drag the corners or edges to crop. Drag inside the frame to move it.")
          .font(.footnote).foregroundStyle(.secondary)
        ViewThatFits(in: .horizontal) {
          HStack(spacing: ReadingStyle.columnSpacing) { photoButtons }
            .fixedSize(horizontal: false, vertical: true)
          VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) { photoButtons }
        }
        .buttonStyle(.bordered).controlSize(.large)
      }.disabled(applying)
    }

    @ViewBuilder private var photoButtons: some View {
      Button {
        cropSelection.wrappedValue = PhotoCropGeometry.turned(cropSelection.wrappedValue)
        quarterTurns = (quarterTurns + 1) % 4
        // A fixed shape such as 16:9 has just turned on its side.
        if aspect != .square, aspect != .original { aspect = .free }
      } label: {
        Label("Rotate 90°", systemImage: "rotate.right").frame(maxHeight: .infinity)
      }
      .accessibilityIdentifier("media-edit-rotate")
      Button {
        cropSelection.wrappedValue = CGRect(x: 0, y: 0, width: 1, height: 1)
        aspect = .free
      } label: {
        Text("Select whole photo").frame(maxHeight: .infinity)
      }
      .accessibilityIdentifier("media-edit-whole-photo")
    }

    private var cropSelection: Binding<CGRect> {
      Binding(
        get: { CGRect(x: left, y: top, width: right - left, height: bottom - top) },
        set: { rect in
          left = rect.minX
          top = rect.minY
          right = rect.maxX
          bottom = rect.maxY
        })
    }

    /// Moving either end shows the frame there, so the cut isn't chosen blind. While dragging,
    /// one seek runs at a time to the nearest keyframe and only the latest position waits;
    /// letting go shows the exact frame.
    private func showFrame(at seconds: Double, exact: Bool = false) {
      guard let player else { return }
      scrubber.show(seconds, on: player, exact: exact)
    }

    @ViewBuilder private func videoControls(_ video: VideoEditSource) -> some View {
      if let player {
        // The video at its own shape, as wide as the column and no taller than the cap.
        MediaEditorVideoSurface(player: player)
          .aspectRatio(videoAspect ?? 16 / 9, contentMode: .fit)
          .frame(maxWidth: .infinity, maxHeight: Self.videoPreviewMaximumHeight)
          .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
          .hairline(cornerRadius: ReadingStyle.mediaRadius)
          .accessibilityIdentifier("media-edit-video-preview")
      }
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
          // Digits of one width, so the label holds still while a handle moves.
          Text("Start: \(start, format: .number.precision(.fractionLength(1))) seconds")
            .monospacedDigit()
          Slider(
            value: Binding(
              get: { start },
              set: { value in
                start = VideoTrimBounds.clampStart(value, duration: video.duration.seconds)
                let bounds = VideoTrimBounds.endRange(
                  start: start, duration: video.duration.seconds)
                end = min(bounds.upperBound, max(bounds.lowerBound, end))
                showFrame(at: start)
              }), in: VideoTrimBounds.startRange(duration: video.duration.seconds),
            onEditingChanged: { editing in if !editing { showFrame(at: start, exact: true) } }
          )
          .accessibilityIdentifier("media-edit-start")
        }
        VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
          Text("End: \(end, format: .number.precision(.fractionLength(1))) seconds")
            .monospacedDigit()
          Slider(
            value: $end,
            in: VideoTrimBounds.endRange(start: start, duration: video.duration.seconds),
            onEditingChanged: { editing in if !editing { showFrame(at: end, exact: true) } }
          )
          .accessibilityIdentifier("media-edit-end")
          .onChange(of: end) { showFrame(at: end) }
        }
        Text("Selected: \(end-start, format: .number.precision(.fractionLength(1))) seconds")
          .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
          .accessibilityIdentifier("media-edit-duration")
        Button {
          guard case .videoTrim(let trim) = selection?.operation else { return }
          player?.currentItem?.forwardPlaybackEndTime = CMTime(
            value: trim.end.value, timescale: trim.end.timescale)
          player?.seek(
            to: CMTime(value: trim.start.value, timescale: trim.start.timescale),
            toleranceBefore: .zero, toleranceAfter: .zero)
          player?.play()
        } label: {
          Label("Preview selected clip", systemImage: "play.fill")
        }
        .buttonStyle(.bordered).controlSize(.large)
        .accessibilityIdentifier("media-edit-preview-clip")
        Text("Select up to 140 seconds from a local video of up to 10 minutes.")
          .font(.footnote).foregroundStyle(.secondary)
      }.disabled(applying)
    }

    private static let videoPreviewMaximumHeight: CGFloat = 360

    private func minimumVideoSelection(_ video: VideoEditSource) -> Double {
      VideoTrimBounds.minimumSelection(duration: video.duration.seconds)
    }

    private var selection: DraftMediaEdit? {
      switch source {
      case .photo(let photo):
        let crop = MediaPhotoCrop(
          x: left, y: top, width: min(1 - left, right - left), height: min(1 - top, bottom - top),
          sourceWidth: photo.width, sourceHeight: photo.height,
          sourceOrientation: photo.orientation, quarterTurns: quarterTurns)
        let edit = DraftMediaEdit(sourceSHA256: photo.sha256, operation: .photoCrop(crop))
        return edit.isValid(for: request.attachment.contentType) ? edit : nil
      case .video(let video):
        let trim = VideoTrimBounds.quantize(
          start: start, end: end, duration: video.duration.seconds)
        let edit = DraftMediaEdit(sourceSHA256: video.sha256, operation: .videoTrim(trim))
        return edit.isValid(for: request.attachment.contentType) ? edit : nil
      case nil: return nil
      }
    }

    private func load() async {
      guard let loaded = await model.inspectMediaEdit(request), !Task.isCancelled else {
        failed = true
        return
      }
      switch loaded {
      case .photo(let photo):
        if let edit = request.attachment.edit, case .photoCrop(let crop) = edit.operation,
          edit.sourceSHA256 == photo.sha256, crop.sourceWidth == photo.width,
          crop.sourceHeight == photo.height
        {
          left = crop.x
          top = crop.y
          right = crop.x + crop.width
          bottom = crop.y + crop.height
          quarterTurns = crop.quarterTurns ?? 0
        }
        initialEdit = editValues
      case .video(let video):
        end = min(video.duration.seconds, 140)
        if let edit = request.attachment.edit, case .videoTrim(let trim) = edit.operation,
          edit.sourceSHA256 == video.sha256, trim.isValid,
          trim.end.seconds <= video.duration.seconds
        {
          start = VideoTrimBounds.clampStart(
            trim.start.seconds, duration: video.duration.seconds)
          let bounds = VideoTrimBounds.endRange(start: start, duration: video.duration.seconds)
          end = min(bounds.upperBound, max(bounds.lowerBound, trim.end.seconds))
        }
        initialEdit = editValues
        // Sound is best effort, as in the gallery: an audio session that cannot be set up
        // never stops trimming the video.
        let lease = try? await acquireSystemGalleryAudio()
        guard !Task.isCancelled else {
          lease?.release()
          return
        }
        audioLease = lease
        let asset = AVURLAsset(
          url: request.file,
          options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(
              value: AVAssetReferenceRestrictions.forbidAll.rawValue),
            AVURLAssetHTTPCookiesKey: [HTTPCookie](),
          ])
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
          let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
        {
          let shown = size.applying(transform)
          if abs(shown.width) > 0, abs(shown.height) > 0 {
            videoAspect = abs(shown.width) / abs(shown.height)
          }
        }
      }
      source = loaded
    }

    private func apply() {
      guard !applying, let edit = selection else { return }
      player?.pause()
      applying = true
      failed = false
      applyTask = Task {
        if await model.applyMediaEdit(edit, request: request) {
          dismiss()
        } else if !Task.isCancelled {
          failed = true
          applying = false
        }
      }
    }

    private func cancel() {
      applyTask?.cancel()
      applyTask = nil
      model.cancelMediaEdit(request.id)
      player?.pause()
      player?.replaceCurrentItem(with: nil)
      player = nil
      audioLease?.release()
      audioLease = nil
    }
  }

  private struct MediaEditorVideoSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
      let controller = AVPlayerViewController()
      controller.player = player
      controller.allowsPictureInPicturePlayback = false
      return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
      controller.player = player
    }
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
      controller.player?.pause()
      controller.player = nil
    }
  }

  /// Coalesces trim scrubbing: one seek in flight, the newest target queued behind it.
  @MainActor final class VideoFrameScrubber {
    private weak var player: AVPlayer?
    private var pending: (time: CMTime, exact: Bool)?
    private var seeking = false
    func show(_ seconds: Double, on player: AVPlayer, exact: Bool) {
      player.pause()
      self.player = player
      pending = (CMTime(seconds: seconds, preferredTimescale: 600), exact)
      guard !seeking else { return }
      seeking = true
      Task { [weak self] in
        while let self, let target = self.pending, let player = self.player {
          self.pending = nil
          let tolerance = target.exact ? CMTime.zero : CMTime(seconds: 0.5, preferredTimescale: 600)
          _ = await player.seek(
            to: target.time, toleranceBefore: tolerance, toleranceAfter: tolerance)
        }
        self?.seeking = false
      }
    }
  }

  struct ComposerAttachmentThumbnail: View {
    let attachment: DraftAttachment
    let owner: AccountRef
    let attachments: any AttachmentStoring
    /// The whole picture at its own shape instead of a square of its middle.
    var whole = false
    @State private var image: UIImage?
    @State private var duration: Double?
    @State private var loadToken: UInt64 = 0
    @Environment(\.readingServices.gifImages) private var gifImages

    private var identity: ComposerAttachmentThumbnailIdentity {
      ComposerAttachmentThumbnailIdentity(owner: owner, attachment: attachment)
    }

    private var shownAspect: CGFloat {
      guard whole, let size = image?.size, size.width > 0, size.height > 0 else { return 1 }
      return size.width / size.height
    }
    /// The longest side to decode, in pixels.
    private var detail: Double { whole ? 720 : 256 }

    var body: some View {
      // The thumbnail made from the file fades in over its placeholder, as a remote picture
      // does, instead of replacing it in one frame.
      MediaPreviewTile(aspectRatio: shownAspect) {
        ZStack {
          Image(systemName: attachment.contentType?.hasPrefix("video/") == true ? "video" : "photo")
            .font(.system(ReadingStyle.placeholderSymbolStyle)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ReadingStyle.placeholderFill)
          if let image {
            Image(uiImage: image).resizable().scaledToFill().transition(.opacity)
          } else if let gif = attachment.remoteGif, let gifImages {
            // A GIF from the picker has no file here; its picture is the one the picker showed.
            GiphyPreview(
              url: gif.thumbnailURL ?? gif.previewURL, images: gifImages,
              environment: MediaEnvironment(
                isExpensive: false, isConstrained: false, isLowPower: false))
          }
        }
        .animation(ReadingStyle.fade, value: image != nil)
      }
      .aspectRatio(shownAspect, contentMode: .fit)
      .overlay(alignment: .bottomTrailing) {
        if let duration {
          Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
            .mediaBadgeLabel().padding(MediaBadgeMetrics.inset)
            .transition(.opacity)
        }
      }
      .animation(ReadingStyle.fade, value: duration != nil)
      .task(id: identity) {
        loadToken &+= 1
        let token = loadToken
        image = nil
        duration = nil
        guard !Task.isCancelled, !attachment.isRemote else { return }
        let isVideo = attachment.contentType?.hasPrefix("video/") == true
        guard
          isVideo || attachment.contentType == "image/gif"
            || PhotoAltText.supports(attachment.contentType)
        else { return }
        guard
          let file = await ComposerAttachmentIO.resolveURL(
            for: attachment, owner: owner.id, in: attachments),
          !Task.isCancelled, loadToken == token
        else { return }
        if isVideo {
          let asset = AVURLAsset(url: file)
          let generator = AVAssetImageGenerator(asset: asset)
          generator.appliesPreferredTrackTransform = true
          generator.maximumSize = CGSize(width: detail, height: detail)
          let start: Double
          let resolvedDuration: Double?
          if let edit = attachment.edit, case .videoTrim(let trim) = edit.operation {
            start = trim.start.seconds
            resolvedDuration = trim.end.seconds - trim.start.seconds
          } else {
            start = 0
            resolvedDuration = try? await asset.load(.duration).seconds
          }
          guard !Task.isCancelled, loadToken == token else { return }
          duration = resolvedDuration
          if let result = try? await generator.image(
            at: CMTime(seconds: start, preferredTimescale: 600)),
            !Task.isCancelled, loadToken == token
          {
            image = UIImage(cgImage: result.image)
          }
          return
        }
        // A crop shows its own region at about the tile's size, so the whole picture is
        // decoded larger in proportion, within a bound.
        var crop: MediaPhotoCrop?
        if let edit = attachment.edit, case .photoCrop(let value) = edit.operation {
          crop = value
        }
        let fraction = crop.map { min($0.width, $0.height) } ?? 1
        let size = Int(min(whole ? 2048 : 1024, (detail / max(fraction, 0.01)).rounded(.up)))
        guard
          let upright = try? await MediaBackgroundWork.thumbnail(file, maximumDimension: size),
          !Task.isCancelled, loadToken == token
        else { return }
        let pixels =
          (try? PhotoUploadPreparation.turned(upright, quarterTurns: crop?.quarterTurns ?? 0))
          ?? upright
        if let crop,
          let cropped = pixels.cropping(
            to: CGRect(
              x: crop.x * Double(pixels.width), y: crop.y * Double(pixels.height),
              width: crop.width * Double(pixels.width),
              height: crop.height * Double(pixels.height)
            ).integral)
        {
          image = UIImage(cgImage: cropped)
        } else {
          image = UIImage(cgImage: pixels)
        }
      }
    }
  }
#endif
