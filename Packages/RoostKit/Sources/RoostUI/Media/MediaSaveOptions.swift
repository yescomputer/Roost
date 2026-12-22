import Foundation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

struct VideoSaveOptions: View {
  let media: Media
  var access: MediaAccess? = nil
  let save: (MediaDownloadSelection) -> Void
  var body: some View {
    if !(access ?? MediaAccess(warning: nil, isRevealed: false)).canRequestDownload(media) {
      Text("This media is hidden or unavailable.")
        .accessibilityIdentifier("media-download-not-allowed")
    } else {
      Button("Best available quality") { save(.best) }
      ForEach(MediaSavePlanner.videoOptions(media).enumerated(), id: \.element.variant.url) {
        index, option in
        Button {
          save(.video(option.variant.url))
        } label: {
          let quality = QualityEstimate(candidate: option)
          if option.container == .hls {
            Text("HLS video")
          } else if let edge = quality.shortEdge {
            Text("\(edge)p MP4")
          } else if let bitrate = quality.bitrate {
            Text("MP4 · \(bitrate / 1_000) kbps")
          } else {
            Text("Video file \(index + 1)")
          }
        }
      }
    }
  }
}

/// Shared scope names make immediate saves explicit in both a post menu and its gallery.
struct MediaSaveScopeActions: View {
  let media: [Media]
  let save: ([MediaIdentity], MediaDownloadSelection?) -> Void
  var body: some View {
    Button("Save all post media (\(media.count))") { save(media.map(\.id), nil) }
      .disabled(media.isEmpty)
      .accessibilityIdentifier("media-save-all")
    let videos = media.filter { $0.kind == .video }
    if !videos.isEmpty, videos.count != media.count {
      Button("Save post videos only (\(videos.count))") { save(videos.map(\.id), nil) }
        .accessibilityIdentifier("media-save-videos")
    }
  }
}

struct MediaSavePresentation: Identifiable {
  let id = UUID()
  let owner: AccountRef
  let media: [Media]
  let batch: MediaSaveBatch
}

/// Hands a save started from a menu to the page, which reports it in the bottom banner used
/// for other results instead of a modal sheet.
struct MediaSaveFeedback {
  let show: @MainActor (MediaSavePresentation) -> Void
}

/// Progress, then the result. A success fades after a few seconds; a failure stays and opens
/// the per-item results, which hold Retry and Settings.
struct MediaSaveBanner: View {
  let presentation: MediaSavePresentation
  let details: () -> Void
  let dismiss: () -> Void
  /// `.overMedia` over the gallery's photos and video.
  var glass = FloatingGlass.regular
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.openURL) private var openURL
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var batch: MediaSaveBatch { presentation.batch }
  private var failures: [MediaSaveBatch.State] {
    presentation.media.compactMap { batch.states[$0.id] }.filter {
      if case .failed = $0 { true } else { false }
    }
  }
  /// Only missing Photos access has a direct fix, so it offers Settings instead of Details.
  private var settingsURL: URL? {
    #if canImport(UIKit)
      guard !failures.isEmpty, failures.allSatisfy({ $0 == .failed(.notAllowed) }) else {
        return nil
      }
      return URL(string: UIApplication.openSettingsURLString)
    #else
      return nil
    #endif
  }
  private var succeeded: Bool { !batch.running && batch.failedCount == 0 && batch.savedCount > 0 }
  /// The result's symbol takes the spinner's place with the symbol Appear effect as its words
  /// fade in; under Reduce Motion both only fade.
  private var resultTransition: AnyTransition {
    // SwiftUI exempts `AnyTransition.opacity` from isolation checking; it is immutable.
    unsafe reduceMotion ? .opacity : AnyTransition(.symbolEffect).combined(with: .opacity)
  }
  var body: some View {
    // The same card as the other bottom notices, with the same wrapping of its actions.
    let tone: NoticeTone? =
      batch.running ? nil : batch.failedCount > 0 ? .failure : batch.savedCount > 0 ? .success : nil
    return NoticeCardLayout(
      stacked: dynamicType.isAccessibilitySize, tone: tone, noticeID: ObjectIdentifier(batch),
      glass: glass
    ) {
      Group {
        if batch.running {
          Label {
            Text("Saving to Photos…")
          } icon: {
            ProgressView()
          }
        } else if batch.failedCount > 0 {
          Label {
            Text(failure)
          } icon: {
            Image(systemName: NoticeTone.failure.symbol).foregroundStyle(NoticeTone.failure.color)
          }
          .transition(resultTransition)
        } else if batch.savedCount > 0 {
          Label {
            Text("Saved to Photos")
          } icon: {
            Image(systemName: NoticeTone.success.symbol).foregroundStyle(NoticeTone.success.color)
          }
          .transition(resultTransition)
        } else {
          Label("Save cancelled", systemImage: "xmark.circle")
        }
      }
      .foregroundStyle(Color.primary)
    } actions: {
      if !batch.running && batch.failedCount > 0 {
        if let settingsURL {
          Button {
            openURL(settingsURL)
          } label: {
            Text("Open settings").minimumTapTarget()
          }.accessibilityIdentifier("media-save-settings")
        } else {
          Button(action: details) {
            Text("Details").minimumTapTarget()
          }.accessibilityIdentifier("media-save-details")
        }
      }
      NoticeDismissButton(identifier: "media-save-dismiss", action: dismiss)
    }
    // "Saving to Photos…" turns into the result in place: the words and the symbol fade
    // into the new ones and the card takes the new size with motion.
    .animation(
      ReadingStyle.motion(reduced: reduceMotion),
      value: [batch.running, batch.failedCount > 0, batch.savedCount > 0]
    )
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("media-save-notice")
    .task(id: succeeded) {
      guard succeeded else { return }
      try? await Task.sleep(for: .seconds(5))
      if !Task.isCancelled { dismiss() }
    }
  }
  /// A single reason is named, however many items it stopped; mixed reasons give the count
  /// and leave the reasons to Details.
  private var failure: String {
    if let first = failures.first, failures.allSatisfy({ $0 == first }) {
      return mediaSaveMessage(first)
    }
    return String(localized: "Items not saved: \(batch.failedCount)")
  }
}

/// Each item's save, with Stop, Retry and Settings: from a post's menu, a bottom notice's
/// Details and the gallery alike. A few rows, so it opens at half height.
struct MediaSaveResultsView: View {
  let presentation: MediaSavePresentation
  let saver: MediaSaver
  let images: any ImageLoading
  let environment: MediaEnvironment
  /// The presenting surface still allows viewing this media; otherwise rows keep no pictures.
  var allowed = true
  @Environment(\.dismiss) private var dismiss
  @Environment(\.readingServices.mediaOperations) private var operations
  @Environment(\.openURL) private var openURL
  private var batch: MediaSaveBatch { presentation.batch }
  var body: some View {
    NavigationStack {
      ReadingList {
        ForEach(presentation.media.enumerated(), id: \.element.id) { index, media in
          MediaSaveResultRow(
            media: media, index: index, state: batch.states[media.id] ?? .pending,
            owner: presentation.owner, images: images, environment: environment, allowed: allowed)
        }
        if batch.running {
          Button("Stop saving") { batch.cancel() }.disabled(batch.cancelling)
        } else if batch.failedCount > 0 {
          Button("Retry failed items") {
            batch.save(presentation.media.map(\.id), using: saver, failuresOnly: true)
          }
          .accessibilityIdentifier("media-save-retry-failed")
        }
        #if canImport(UIKit)
          if batch.states.values.contains(.failed(.notAllowed)),
            let url = URL(string: UIApplication.openSettingsURLString)
          {
            Button("Open settings") { openURL(url) }
          }
        #endif
      }.navigationTitle("Save results")
        #if canImport(UIKit)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { ToolbarItem(placement: .cancellationAction) { ModalCloseButton { dismiss() } } }
    }
    .presentationDetents([.medium, .large])
    .onChange(of: operations?.owner) {
      if let operations, operations.owner != presentation.owner {
        batch.cancel()
        dismiss()
      }
    }
    // Closing the details leaves the save running; the bottom notice keeps reporting it and
    // "Stop saving" here or there ends it.
  }
}

/// One saved item. The thumbnail follows the batch's own answer: the save already checked the
/// post's access at execution, so no row binds the post again just for a 64 pt picture.
struct MediaSaveResultRow: View {
  let media: Media
  let index: Int
  let state: MediaSaveBatch.State
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  /// The presenting surface still allows viewing this media.
  var allowed = true
  private var showsThumbnail: Bool {
    guard allowed else { return false }
    switch state {
    case .failed(.contentRestricted), .failed(.visibilityUnknown),
      .failed(.visibilityReadFailed):
      return false
    default: return true
    }
  }
  var body: some View {
    HStack(alignment: .top, spacing: ReadingStyle.cardInset) {
      // Every row keeps the picture's column, so the text lines up with or without one.
      Group {
        if showsThumbnail, let url = media.previewURL,
          let resource = try? ImageVariantResolver.resolve(url)
        {
          MediaPreviewTile(aspectRatio: 1) {
            RemoteImage(
              request: ImageRequest(
                resource: resource, access: .account(owner),
                environment: environment, maximumDimension: 240),
              loader: images, contentMode: .fill)
          }
        } else {
          Rectangle().fill(ReadingStyle.placeholderFill)
            .overlay {
              Image(systemName: "photo").font(.system(ReadingStyle.placeholderSymbolStyle))
                .foregroundStyle(.secondary)
            }
        }
      }
      .frame(width: Self.thumbnail, height: Self.thumbnail)
      .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.controlRadius))
      .hairline(cornerRadius: ReadingStyle.controlRadius)
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        Text("Media \(index + 1)").font(ReadingStyle.name)
        MediaSaveStateLine(state: state)
        if let alt = media.alt { Text(alt).font(.footnote).foregroundStyle(.secondary) }
      }
    }.padding(.vertical, ReadingStyle.inlineGap)
  }
  private static let thumbnail: CGFloat = 64
}

/// One item's save, with the symbol of how it went.
private struct MediaSaveStateLine: View {
  let state: MediaSaveBatch.State
  var body: some View {
    let message = Text(mediaSaveMessage(state))
    switch state {
    case .pending, .cancelled: message.font(.footnote).foregroundStyle(.secondary)
    case .preparing, .submitting: StatusRow(working: message)
    case .saved: StatusRow(tone: .success, message)
    case .failed: StatusRow(tone: .failure, message)
    }
  }
}

func mediaSaveMessage(_ state: MediaSaveBatch.State) -> String {
  switch state {
  case .pending: String(localized: "Not saved yet")
  case .preparing: String(localized: "Preparing media…")
  case .submitting: String(localized: "Adding to Photos…")
  case .cancelled: String(localized: "Save cancelled")
  case .saved(let result):
    result.semanticKind == .animatedGIF
      ? String(localized: "Saved to Photos as a video") : String(localized: "Saved to Photos")
  case .failed(.noDirectFile): String(localized: "This video has no supported download source.")
  case .failed(.hlsLiveStream):
    String(localized: "This stream is still live. Save a completed video instead.")
  case .failed(.hlsEncrypted): String(localized: "This encrypted stream cannot be exported.")
  case .failed(.hlsUnsupported):
    String(localized: "This HLS playlist is incomplete or uses an unsupported format.")
  case .failed(.hlsExportFailed):
    String(localized: "The downloaded stream could not be exported as a video.")
  case .failed(.unsupported): String(localized: "This media can't be saved.")
  case .failed(.notAllowed):
    String(localized: "Roost isn't allowed to add to Photos. You can allow it in Settings.")
  case .failed(.restricted): String(localized: "Adding to Photos is restricted on this device.")
  case .failed(.offline): String(localized: "You're offline. Try again when the network is back.")
  case .failed(.tooLarge): String(localized: "This file is too large to save.")
  case .failed(.downloadFailed): String(localized: "The file couldn't be downloaded. Try again.")
  case .failed(.invalidFile):
    String(localized: "The downloaded file isn't a valid photo or video.")
  case .failed(.saveFailed): String(localized: "Couldn't save to Photos. Try again.")
  case .failed(.downloadNotAllowed):
    String(localized: "X does not allow downloading this video.")
  case .failed(.downloadPermissionMissing):
    String(localized: "X did not provide this video's download permission.")
  case .failed(.downloadPermissionReadFailed):
    String(localized: "Could not check this video's download permission. Try again.")
  case .failed(.visibilityUnknown):
    String(localized: "X did not confirm this post is visible. Try again.")
  case .failed(.visibilityReadFailed):
    String(localized: "Could not check this post's visibility. Try again.")
  case .failed(.contentRestricted):
    String(localized: "X has not allowed downloading this media, or the media is hidden.")
  }
}
