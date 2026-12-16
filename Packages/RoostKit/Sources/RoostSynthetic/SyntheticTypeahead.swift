#if DEBUG
  import CoreGraphics
  import Foundation
  public import RoostIdentity
  public import RoostMedia
  import RoostNetworking
  import RoostLive
  public import RoostDomain
  import RoostProtocol

  /// Local completion for the synthetic account: it never sends a request and answers with
  /// fixed people and topics, so a UI test can select and remove a suggestion without a server.
  public nonisolated struct SyntheticTypeahead: TypeaheadSearching {
    public init() {}

    public func typeahead(context: TypeaheadContext, text: String, owner: AccountRef)
      async throws -> TypeaheadResults
    {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      let prefix =
        trimmed.first == "@" || trimmed.first == "#"
        ? String(trimmed.dropFirst()).lowercased() : trimmed.lowercased()
      // The two timeline people keep their timeline names, so a person reads the same in a
      // suggestion as in a post. Handles stay within X's 15-character limit so the normalizer
      // keeps them. Like X, a prefix matches the handle or any word of the name.
      let author = SyntheticTimelines.author
      let reader = SyntheticTimelines.reader
      let people = [
        (author.id, author.name, author.username, true),
        (reader.id, reader.name, reader.username, true),
        ("900003", "Synthetic Refused", "synthetic_x", false),
      ].filter { _, name, username, _ in
        prefix.isEmpty || username.lowercased().hasPrefix(prefix)
          || name.lowercased().split(separator: " ").contains { $0.hasPrefix(prefix) }
      }.compactMap { id, name, username, eligible in
        TypeaheadUser(
          id: UserIdentity(userID: id), name: name, username: username, mediaTagging: eligible)
      }
      let topics = ["#synthetic", "#coffee", "#roost"].compactMap { TypeaheadTopic(topic: $0) }
        .filter { topic in
          context != .hashtag || prefix.isEmpty
            || topic.topic.dropFirst().lowercased().hasPrefix(prefix)
        }
      return TypeaheadResults(
        context: context, query: prefix,
        users: context == .hashtag ? [] : people,
        topics: context == .mention || context == .photoTagging ? [] : topics)
    }
  }

  /// Three fixed GIPHY results, so the picker's grid works without a reviewed search record.
  public nonisolated struct SyntheticGifSearch: GifSearching {
    public init() {}

    private var page: GifPage {
      GifPage(
        items: (1...3).compactMap { index in
          // A GIPHY-shaped address so the production resolver and draft attachment accept it;
          // the synthetic assembly supplies a local loader, so nothing is fetched.
          guard
            let address = URL(
              string: "https://media3.giphy.com/media/v1.synthetic/synthetic\(index)/giphy.gif")
          else { return nil }
          return GifCandidate(
            assetID: "synthetic\(index)", provider: .giphy, altText: "Synthetic GIF \(index)",
            previewURL: address, thumbnailURL: address, width: 480, height: 400)
        }, nextCursor: nil)
    }

    public func category(_ category: GifCategory, owner: AccountRef) async throws -> GifPage {
      page
    }
    public func search(_ query: String, cursor: String?, owner: AccountRef) async throws
      -> GifPage
    {
      page
    }
  }

  /// A local stand-in for the GIF preview loader: it answers with generated pixels and never
  /// creates a request. The synthetic account therefore sends nothing outbound.
  public final class SyntheticGifImages: ImageLoading, Sendable {
    public init() {}
    public func validateAccess(_ access: ImageAccess) async throws {
      try await PublicImageAuthorization().validate(access, credential: nil)
    }
    public func load(_ request: ImageRequest) async throws -> LoadedImage {
      let decoded = try SyntheticGifImages.image()
      guard let candidate = request.resource.candidates.first else {
        throw ImageLoadError.invalidRequest
      }
      return LoadedImage(decoded: decoded, candidate: candidate, source: .network)
    }
    public func preview(_ request: ImageRequest) async throws -> LoadedImage? { nil }

    static func image() throws -> DecodedImage {
      let size = 8
      var pixels = [UInt8](repeating: 0, count: size * size * 4)
      for index in pixels.indices { pixels[index] = index % 2 == 0 ? 255 : 96 }
      guard
        let provider = CGDataProvider(data: Data(pixels) as CFData),
        let image = unsafe CGImage(
          width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
          bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
      else { throw ImageLoadError.invalidImage }
      return try DecodedImage(
        image: image, sourceWidth: size, sourceHeight: size, requestedMaximumDimension: size)
    }
  }
#endif
