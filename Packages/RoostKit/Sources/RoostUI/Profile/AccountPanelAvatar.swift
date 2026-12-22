#if canImport(UIKit)
  package import CoreGraphics
  package import Foundation
  package import RoostIdentity
  import RoostMedia
  package import SwiftUI

  /// Account switching shows cached pictures without requesting another account's remote data.
  /// The current account passes the picture its tab already loaded, so the corner never stays
  /// gray while that picture exists, or reads it (`current`); other accounts keep the cached
  /// preview alone.
  package struct AccountPanelAvatar: View {
    let owner: AccountRef
    let url: URL?
    let reading: ReadingServices?
    var diameter: CGFloat = 40
    /// The account's picture already loaded elsewhere, shown until a sharper preview is read.
    var loaded: CGImage? = nil
    /// Shown in place of the generic placeholder while there is no picture, so two accounts
    /// without one can be told apart.
    var initial: String? = nil
    /// The account in use: its own picture may be read when no copy is saved.
    var current = false
    @Environment(\.displayScale) private var scale
    @State private var picture: CGImage?
    package init(
      owner: AccountRef, url: URL?, reading: ReadingServices?, diameter: CGFloat = 40,
      loaded: CGImage? = nil, initial: String? = nil, current: Bool = false
    ) {
      self.owner = owner
      self.url = url
      self.reading = reading
      self.diameter = diameter
      self.loaded = loaded
      self.initial = initial
      self.current = current
    }
    private struct Input: Hashable {
      let owner: AccountRef
      let url: URL?
      let scale: CGFloat
      let diameter: CGFloat
    }
    package var body: some View {
      Group {
        if let picture = picture ?? loaded {
          Image(decorative: picture, scale: scale).resizable()
        } else if let initial {
          Circle().fill(ReadingStyle.placeholderFill)
            .overlay {
              Text(verbatim: initial).font(.system(size: diameter * 0.45, weight: .semibold))
                .foregroundStyle(.primary)
            }
        } else {
          Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
        }
      }.frame(width: diameter, height: diameter).clipShape(Circle())
        // The same edge as every other account picture, so a white picture keeps its outline.
        .hairline(in: Circle())
        .task(id: Input(owner: owner, url: url, scale: scale, diameter: diameter)) {
          picture = nil
          guard let reading, let url, let resource = try? ImageVariantResolver.resolve(url) else {
            return
          }
          let pixels = max(1, Int(diameter * scale))
          let request = ImageRequest(
            resource: resource, access: .account(owner),
            environment: reading.network.environment, maximumDimension: pixels)
          if let preview = try? await reading.images.preview(request), !Task.isCancelled {
            picture = AccountAvatarModel.circle(preview.decoded.image, pixels: pixels)
          } else if current, !Task.isCancelled,
            let image = try? await reading.images.load(request), !Task.isCancelled
          {
            picture = AccountAvatarModel.circle(image.decoded.image, pixels: pixels)
          }
        }
    }
  }
#endif
