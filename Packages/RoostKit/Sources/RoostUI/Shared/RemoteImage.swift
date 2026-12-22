import Foundation
public import RoostMedia
public import SwiftUI

public struct RemoteImage: View {
  private struct TaskKey: Hashable {
    let request: ImageRequest.Identity
    let loader: ObjectIdentifier
    let retry: UInt64
  }
  private struct DecodedSize: Equatable {
    let width: Int
    let height: Int
  }
  private let request: ImageRequest
  private let loader: any ImageLoading
  private let mode: ContentMode
  private let showsRetryControl: Bool
  private let avatarDiameter: CGFloat?
  private let imageLabel: String?
  private let onLoadedChange: ((Bool) -> Void)?
  private let onPhaseChange: ((ImagePresentationPhase) -> Void)?
  private let onDecodedDimensions: ((Int, Int) -> Void)?
  @State private var presentationBox = LazyStateBox<ImagePresentation>()
  private var presentation: ImagePresentation { presentationBox.value }
  @State private var retry: UInt64 = 0

  public init(
    request: ImageRequest, loader: any ImageLoading, contentMode: ContentMode = .fit,
    showsRetryControl: Bool = true, avatarDiameter: CGFloat? = nil, imageLabel: String? = nil,
    onLoadedChange: ((Bool) -> Void)? = nil,
    onPhaseChange: ((ImagePresentationPhase) -> Void)? = nil,
    onDecodedDimensions: ((Int, Int) -> Void)? = nil
  ) {
    self.request = request
    self.loader = loader
    mode = contentMode
    self.showsRetryControl = showsRetryControl
    self.avatarDiameter = avatarDiameter
    self.imageLabel = imageLabel
    self.onLoadedChange = onLoadedChange
    self.onPhaseChange = onPhaseChange
    self.onDecodedDimensions = onDecodedDimensions
  }
  /// A new quality or size of the same picture keeps showing the current pixels meanwhile.
  private var displayedImage: LoadedImage? {
    presentation.displays(request, loader: loader) ? presentation.image : nil
  }
  private var decodedSize: DecodedSize? {
    guard let decoded = displayedImage?.decoded else { return nil }
    return DecodedSize(width: decoded.sourceWidth, height: decoded.sourceHeight)
  }
  private var phase: ImagePresentationPhase {
    presentation.owns(request, loader: loader) ? presentation.phase : .loading
  }
  @ViewBuilder private var pixels: some View {
    Group {
      if let image = displayedImage {
        Group {
          if let imageLabel {
            Image(image.decoded.image, scale: 1, label: Text(imageLabel)).resizable()
          } else {
            Image(decorative: image.decoded.image, scale: 1).resizable()
          }
        }.aspectRatio(contentMode: mode)
          .transition(.opacity)
      } else {
        Rectangle().fill(ReadingStyle.placeholderFill)
          .overlay {
            if phase == .failed, avatarDiameter != nil {
              Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
                .foregroundStyle(.secondary)
            } else if phase == .failed {
              Image(systemName: "photo").font(.system(ReadingStyle.placeholderSymbolStyle))
                .foregroundStyle(.secondary)
            }
          }
          .frame(minHeight: 80)
      }
    }
    // An image that had to come over the network fades in; one from a cache is just there,
    // and a sharper version replacing a cached preview swaps in place.
    .animation(
      displayedImage?.source == .network ? ReadingStyle.fade : nil,
      value: displayedImage != nil)
  }
  public var body: some View {
    // Keep lifecycle modifiers on one stable view. A Group in a Form can disappear
    // when its placeholder is replaced and cancel the image that has just arrived.
    ZStack {
      if let diameter = avatarDiameter {
        pixels.frame(width: diameter, height: diameter).clipShape(Circle())
      } else {
        pixels
      }
    }
    // Loading shows the quiet placeholder only; a spinner on every image and avatar is noise.
    .overlay(alignment: avatarDiameter == nil ? .topTrailing : .center) {
      if phase == .failed, showsRetryControl {
        RemoteImageRetryButton(padding: avatarDiameter == nil ? 8 : 0) {
          retry &+= 1
        }
      }
    }
    .task(id: TaskKey(request: request.identity, loader: ObjectIdentifier(loader), retry: retry)) {
      // Reappearing keeps an image this request already finished.
      guard !(presentation.owns(request, loader: loader) && presentation.phase == .loaded) else {
        return
      }
      presentation.start(request, using: loader)
    }
    // Only an image that failed for want of a path loads again by itself, once per new path.
    // The modifier reads the path in its own body, so a path report never runs this one, and
    // it is always attached, so a path that returns right after the failure is not missed.
    .modifier(
      RemoteImageNetworkRetry {
        if phase == .failed, presentation.failedWithoutPath { retry &+= 1 }
      }
    )
    .onChange(of: displayedImage != nil, initial: true) { onLoadedChange?(displayedImage != nil) }
    .onChange(of: phase, initial: true) { onPhaseChange?(phase) }
    .onChange(of: decodedSize, initial: true) {
      if let decodedSize { onDecodedDimensions?(decodedSize.width, decodedSize.height) }
    }
    // Leaving the screen stops the request under way; a loaded image stays for the return.
    .onDisappear { presentationBox.existing?.suspend() }
  }
}

struct RemoteImageRetryButton: View {
  let padding: CGFloat
  /// The gallery's controls respond to a press; a row's stay still (`FloatingGlass`).
  var interactive = false
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      // The arrow stops growing before it reaches the circle's edge, and stays centred.
      Label("Retry image", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
        .font(.body.weight(.semibold)).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(width: ReadingStyle.minimumTap, height: ReadingStyle.minimumTap)
        .foregroundStyle(.white)
        .floatingGlass(in: Circle(), style: .overMedia, interactive: interactive)
        .contentShape(Circle())
        .accessibilityShowsLargeContentViewer()
    }
    .buttonStyle(.plain)
    .padding(padding)
    .accessibilityIdentifier("retry-image")
  }
}

struct RemoteImageNetworkRetry: ViewModifier {
  @Environment(\.networkPath) private var networkPath
  let onSatisfiedPath: () -> Void

  func body(content: Content) -> some View {
    content.onChange(of: networkPath) {
      if networkPath.isSatisfied { onSatisfiedPath() }
    }
  }
}
