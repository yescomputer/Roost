import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import RoostProtocol
import RoostText
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import RoostUI

#if canImport(UIKit)
  import Vision
#endif

private actor ExportImages: ImageLoading {
  var requests: [ImageRequest] = []
  var ownerValid = true
  var held = false
  private let starts = AsyncStream<Int>.makeStream()
  private var pending: [Int: CheckedContinuation<LoadedImage, any Error>] = [:]
  let image: LoadedImage
  let offline: Bool
  let cached: Bool
  init(_ image: LoadedImage, offline: Bool = false, cached: Bool = false) {
    self.image = image
    self.offline = offline
    self.cached = cached
  }
  func started() -> AsyncStream<Int> { starts.stream }
  func hold() { held = true }
  func revoke() { ownerValid = false }
  func validateAccess(_ access: ImageAccess) throws {
    if !ownerValid { throw OwnershipError.superseded }
  }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    requests.append(request)
    let index = requests.count
    if held {
      return try await withCheckedThrowingContinuation {
        pending[index] = $0
        starts.continuation.yield(index)
      }
    }
    if request.resource.candidate(for: .large)?.url.lastPathComponent == "missing.png" {
      throw ImageLoadError.http(404)
    }
    if offline { throw URLError(.notConnectedToInternet) }
    return image
  }
  func complete(_ index: Int) { pending.removeValue(forKey: index)?.resume(returning: image) }
  func preview(_ request: ImageRequest) -> LoadedImage? { cached ? image : nil }
}

struct PostImageExportTests {
  private let owner = AccountRef(id: AccountID(userID: "export-owner"), sessionGeneration: 7)
  private let environment = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)
  private func bitmap(_ red: CGFloat = 1, width: Int = 16) throws -> CGImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: width, height: 12, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: red, green: 0, blue: 1 - red, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: 12))
    return try #require(context.makeImage())
  }
  private func loaded(stale: Bool = false, width: Int = 16) throws -> LoadedImage {
    LoadedImage(
      decoded: try DecodedImage(
        image: bitmap(width: width), sourceWidth: width,
        sourceHeight: 12, requestedMaximumDimension: width),
      candidate: ImageCandidate(
        url: URL(string: "https://example.invalid/image.png")!, quality: .large),
      source: .network, isStale: stale)
  }
  private func media(_ index: Int, missing: Bool = false) -> Media {
    Media(
      id: .remote(String(index)), kind: index == 1 ? .animatedGIF : index == 2 ? .video : .image,
      previewURL: URL(string: "https://example.invalid/\(missing ? "missing" : String(index)).png"),
      alt: "Description \(index)", width: 16, height: 12, durationMilliseconds: nil, variants: [])
  }
  private func snapshot(
    text: String = "Start 完整正文 👩🏽‍💻 العربية End", media: [Media] = [],
    quote: QuoteRowModel? = nil, card: PostCard? = nil, article: ArticlePreview? = nil,
    mediaWarning: PostMediaWarning? = nil
  ) -> PostImageSnapshot {
    PostImageSnapshot(
      PostRowModel(
        id: PostIdentity(postID: "post"), owner: owner, revision: 9,
        author: UserRowModel(
          id: UserIdentity(userID: "author"), name: "作者 Author", username: "author",
          avatar: nil, bio: nil, followers: nil, following: nil, available: true),
        text: AttributedString(text), createdAt: nil, counts: [.likes: 999], media: media,
        quote: quote,
        repostedBy: nil, article: article, available: true, viewer: [.liked: true],
        card: card, mediaWarning: mediaWarning))
  }

  @Test func staticPreviewHintRequiresVideoOrGIFInTheExportedMedia() {
    #expect(!snapshot().hasVideoOrGIF)
    #expect(!snapshot(media: [media(3)]).hasVideoOrGIF)
    for index in [1, 2] {
      #expect(snapshot(media: [media(index)]).hasVideoOrGIF)
      let content = PostImageContent(
        id: PostIdentity(postID: "quoted"), author: snapshot().post.author,
        text: AttributedString("Quoted media"), createdAt: nil, media: [media(index)], card: nil,
        article: nil, available: true, deeperQuote: false)
      let quote = QuoteRowModel(
        id: content.id, author: "Quoted", text: content.text, available: true,
        exportContent: content)
      #expect(snapshot(quote: quote).hasVideoOrGIF)
      #expect(
        !snapshot(media: [media(index)], mediaWarning: PostMediaWarning(title: "Hidden", text: nil))
          .hasVideoOrGIF)
    }
  }

  @Test func warnedMediaIsOmittedFromExportsAndKeepsAMaskedPlaceholder() {
    let warning = PostMediaWarning(title: "Synthetic warning", text: "Synthetic body")
    let photo = media(3)
    let quoteContent = PostImageContent(
      id: PostIdentity(postID: "quoted"),
      author: UserRowModel(
        id: UserIdentity(userID: "synthetic-quoted"), name: "SYNTHETIC", username: "synthetic",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString("Quoted"),
      createdAt: nil, media: [photo], card: nil, article: nil, available: true,
      deeperQuote: false)
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "quoted"), author: "Quoted", text: AttributedString("Quoted"),
      available: true, exportContent: quoteContent, mediaWarning: warning)
    let ordinaryQuote = QuoteRowModel(
      id: PostIdentity(postID: "quoted"), author: "Quoted", text: AttributedString("Quoted"),
      available: true, exportContent: quoteContent)
    let warnedQuote = snapshot(quote: quote)
    #expect(warnedQuote.quote?.media.isEmpty == true)
    #expect(warnedQuote.quote?.hiddenMediaWarning == warning)
    #expect(warnedQuote.post.media.isEmpty)
    let ordinary = snapshot(quote: ordinaryQuote)
    #expect(ordinary.quote?.media.map(\.id) == [photo.id])
    #expect(ordinary.quote?.hiddenMediaWarning == nil)
    let root = snapshot(media: [photo], mediaWarning: warning)
    #expect(root.post.media.isEmpty)
    #expect(root.post.hiddenMediaWarning == warning)
  }

  @Test func sameSnapshotProjectorIncludesQuoteAuthorMediaAndOnlyOneLevel() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let first = PostIdentity(postID: "first")
    let quoted = PostIdentity(postID: "quoted")
    let author = UserIdentity(userID: "quoted-author")
    var main = PostPatch(id: first)
    var quote = PostPatch(id: quoted)
    main.content = .value(
      .plain(TextDocument(rawText: "Outer", textRevision: "1", indexUnit: .unicodeScalar)))
    main.quote = .value(.present(quoted))
    quote.author = .value(author)
    quote.content = .value(
      .plain(TextDocument(rawText: "Quoted original", textRevision: "1", indexUnit: .unicodeScalar))
    )
    quote.media = .value([media(1), media(2)])
    quote.quote = .value(.present(PostIdentity(postID: "deeper")))
    var user = UserPatch(id: author, fetchedAt: .now)
    user.name = .value("Quoted Author")
    user.username = .value("quoted")
    var delta = EntityDelta()
    delta.posts = [main, quote]
    delta.users = [user]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "entry"), sortIndex: "opaque",
      content: .item(.post(.present(first), repost: nil)))
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: query, direction: .refresh,
        instructions: [.add([entry])]), issues: [])
    try await store.commit(
      batch, ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let rows = try await TimelineProjector().project(store.snapshot(binding))
    guard case .post(let row) = rows.first?.children.first?.content else {
      Issue.record("Projected post missing")
      return
    }
    let result = PostImageSnapshot(row)
    #expect(result.owner == owner && result.contents.count == 2)
    #expect(result.quote?.author?.username == "quoted")
    #expect(result.quote?.text == AttributedString("Quoted original"))
    #expect(result.quote?.media.map(\.id) == [media(1).id, media(2).id])
    #expect(result.quote?.deeperQuote == true)
  }

  @Test func assetsKeepOrderMissingAndStaleFactsWithBoundedRequests() async throws {
    let loader = ExportImages(try loaded(stale: true))
    let value = snapshot(media: [media(0), media(1, missing: true), media(2), media(3)])
    let assets = try await PostImageAssetPreparer.prepare(
      value, loader: loader, environment: environment,
      limits: PostImageExportLimits())
    #expect(assets.hasStaleImages)
    guard case .missing = assets.values[.media(0, 1)] else {
      Issue.record("404 was not explicit")
      return
    }
    // Loads run a few at a time, so they may start in any order.
    #expect(
      Set(await loader.requests.map { $0.resource.candidate(for: .large)?.url.lastPathComponent })
        == ["0.png", "missing.png", "2.png", "3.png"])
    #expect(await loader.requests.count == 4)
    #expect(
      await loader.requests.allSatisfy {
        $0.access == .account(owner) && $0.maximumDimension == 768
      })
  }

  @Test func oversizedAssetsAndCharactersAreRefused() async throws {
    await #expect(throws: PostImageExportFailure.assetBudgetExceeded) {
      try await PostImageAssetPreparer.prepare(
        snapshot(media: [media(0)]), loader: ExportImages(try loaded(width: 4_097)),
        environment: environment, limits: PostImageExportLimits())
    }
    let loader = ExportImages(try loaded())
    await #expect(throws: PostImageExportFailure.tooMuchContent) {
      try await PostImageAssetPreparer.prepare(
        snapshot(text: String(repeating: "文", count: 80_001)),
        loader: loader, environment: environment, limits: PostImageExportLimits())
    }
    #expect(await loader.requests.isEmpty)
    await #expect(throws: PostImageExportFailure.assetBudgetExceeded) {
      try await PostImageAssetPreparer.prepare(
        snapshot(media: [media(0)]), loader: loader,
        environment: environment, limits: PostImageExportLimits(maximumAssetBytes: 1))
    }
  }

  @Test func offlineCacheIsMarkedButAnHTTP404KeepsItsMissingPlaceholder() async throws {
    let loader = ExportImages(try loaded(stale: true), offline: true, cached: true)
    let assets = try await PostImageAssetPreparer.prepare(
      snapshot(media: [media(0), media(1, missing: true)]),
      loader: loader, environment: environment, limits: PostImageExportLimits())
    #expect(assets.hasStaleImages)
    guard case .image(_, let stale) = assets.values[.media(0, 0)],
      case .missing = assets.values[.media(0, 1)]
    else {
      Issue.record("Offline/404 results mixed")
      return
    }
    #expect(stale)
  }

  @Test func largerCachedGalleryImageIsBoundedWithoutASecondRequest() async throws {
    let loader = ExportImages(try loaded(width: 1_024))
    let assets = try await PostImageAssetPreparer.prepare(
      snapshot(media: [media(0)]), loader: loader,
      environment: environment, limits: PostImageExportLimits())
    guard case .image(let image, _) = assets.values[.media(0, 0)] else {
      Issue.record("Bounded image missing")
      return
    }
    #expect(image.width == 768 && image.height == 9)
    #expect(await loader.requests.count == 1)
  }

  @Test func unsafeOutputGeometryIsRefusedBeforeBitmapAllocation() throws {
    let limits = PostImageExportLimits()
    for size in [
      CGSize(width: CGFloat.infinity, height: 1), CGSize(width: 540, height: CGFloat.nan),
      CGSize(width: 0, height: 1), CGSize(width: 540, height: 6_000),
      CGSize(width: 20_000, height: 1),
    ] {
      #expect(throws: PostImageExportFailure.tooMuchContent) { try limits.validate(size: size) }
    }
    try limits.validate(size: CGSize(width: 540, height: 5_000))
    #expect(throws: PostImageExportFailure.tooMuchContent) {
      try PostImageExportLimits(maximumPixels: Int.max).validate(size: CGSize(width: 1, height: 1))
    }
  }

  @Test(.timeLimit(.minutes(1))) func cancelledOrRevokedOwnerRejectsLateAssets() async throws {
    for revoke in [false, true] {
      let loader = ExportImages(try loaded())
      await loader.hold()
      var started = await loader.started().makeAsyncIterator()
      let task = Task {
        try await PostImageAssetPreparer.prepare(
          snapshot(media: [media(0)]), loader: loader,
          environment: environment, limits: PostImageExportLimits())
      }
      #expect(await started.next() == 1)
      if revoke { await loader.revoke() } else { task.cancel() }
      await loader.complete(1)
      do {
        _ = try await task.value
        Issue.record("Late export accepted")
      } catch { #expect(revoke ? error is OwnershipError : error is CancellationError) }
    }
    let loader = ExportImages(try loaded())
    await loader.revoke()
    await #expect(throws: OwnershipError.superseded) {
      try await PostImageAssetPreparer.prepare(
        snapshot(), loader: loader, environment: environment,
        limits: PostImageExportLimits())
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func cancellingModelDoesNotRetainOrAttachLateGeneration() async throws {
    let loader = ExportImages(try loaded())
    await loader.hold()
    var started = await loader.started().makeAsyncIterator()
    var model: PostImageExportModel? = PostImageExportModel()
    weak let weakModel = model
    model?.generate(
      snapshot(media: [media(0)]), images: loader, environment: environment,
      colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
      layoutDirection: .leftToRight)
    #expect(await started.next() == 1)
    model?.cancel()
    #expect(model?.artifact == nil && model?.preparing == false)
    model = nil
    #expect(weakModel == nil)
    await loader.complete(1)
    await Task.yield()
    #expect(weakModel == nil)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func optionTogglesRenderAgainWithoutLoadingTheAssetsAgain() async throws {
    let loader = ExportImages(try loaded())
    let model = PostImageExportModel()
    let value = snapshot(media: [media(0)])
    for options in [
      PostImageRenderOptions(), PostImageRenderOptions(style: .dark, showsQRCode: true),
    ] {
      model.generate(
        value, images: loader, environment: environment, colorScheme: .light,
        dynamicType: .large, locale: Locale(identifier: "en"), layoutDirection: .leftToRight,
        options: options)
      while model.preparing { await Task.yield() }
    }
    #expect(await loader.requests.count == 1)
    // Closing the sheet drops them; a revoked owner is still refused with cached assets.
    model.cancel()
    model.generate(
      value, images: loader, environment: environment, colorScheme: .light,
      dynamicType: .large, locale: Locale(identifier: "en"), layoutDirection: .leftToRight)
    while model.preparing { await Task.yield() }
    #expect(await loader.requests.count == 2)
    await loader.revoke()
    model.generate(
      value, images: loader, environment: environment, colorScheme: .light,
      dynamicType: .large, locale: Locale(identifier: "en"), layoutDirection: .leftToRight,
      options: PostImageRenderOptions(style: .paper))
    while model.preparing { await Task.yield() }
    #expect(model.artifact == nil && model.failure == .renderingFailed)
    #expect(await loader.requests.count == 2)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func regenerateIsOfferedOnlyAfterGenerationOrAssetFailure() async throws {

    let model = PostImageExportModel()
    #expect(!model.canRegenerate)
    let loader = ExportImages(try loaded())
    model.generate(
      snapshot(), images: loader, environment: environment,
      limits: PostImageExportLimits(maximumCharacters: 1), colorScheme: .light,
      dynamicType: .large, locale: Locale(identifier: "en"), layoutDirection: .leftToRight)
    while model.preparing { await Task.yield() }
    #expect(model.failure == .tooMuchContent && model.canRegenerate)
    model.cancel()
    #expect(!model.canRegenerate)
    #if canImport(UIKit)
      for missing in [true, false] {
        model.generate(
          snapshot(media: [media(0, missing: missing)]), images: loader, environment: environment,
          colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
          layoutDirection: .leftToRight)
        while model.preparing { await Task.yield() }
        #expect(model.artifact != nil && model.failure == nil)
        #expect(model.canRegenerate == missing)
      }
    #endif
  }

  #if canImport(UIKit)
    @Test(.timeLimit(.minutes(1))) @MainActor
    func missingQuoteAndPollImagesAreExplicitWithoutViewerChoiceResultsOrFullArticleClaim() throws {
      let card = PostCard(
        kind: .poll, url: URL(string: "https://example.invalid/poll")!,
        poll: PostPoll(
          id: "card://private-card-identity",
          choices: [
            .init(
              id: "choice1", label: "Choice Alpha", votes: 87513,
              image: .init(
                url: URL(string: "https://example.invalid/missing.png")!, width: nil, height: nil,
                alt: nil)),
            .init(id: "choice2", label: "Choice Bravo", votes: 96824),
          ], selectedChoiceID: "choice2"))
      let value = snapshot(
        text: "ORIGINAL_END",
        quote: QuoteRowModel(
          id: PostIdentity(postID: "gone"),
          author: nil, text: nil, available: false), card: card,
        article: ArticlePreview(
          id: "public-preview", title: "Article title", preview: "Preview text"))
      let assets = PostImageAssets(hasStaleImages: true)
      let image = try PostImageRenderer.render(
        value, assets: assets, limits: PostImageExportLimits(),
        colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
        layoutDirection: .leftToRight)
      let recognition = VNRecognizeTextRequest()
      recognition.recognitionLanguages = ["en-US"]
      recognition.recognitionLevel = .accurate
      try VNImageRequestHandler(cgImage: image).perform([recognition])
      let text =
        recognition.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        ?? ""
      for expected in [
        "Quoted post unavailable", "Preview image unavailable", "Choice Alpha", "Choice Bravo",
        "Article preview only", "Preview text", "offline cache", "ORIGINAL_END",
      ] { #expect(text.contains(expected)) }
      #expect(!text.contains("Avatar unavailable"))
      #expect(!text.contains("Original text and one level"))
      #expect(
        !text.contains("87513") && !text.contains("96824") && !text.contains("choice2")
          && !text.contains("private-card"))
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func bitmapIncludesFourOrderedMediaAndQuotedAuthorWithExplicitStaticLabels() throws {
      let quoted = PostImageContent(
        id: PostIdentity(postID: "quoted"),
        author: UserRowModel(
          id: UserIdentity(userID: "q"), name: "Quoted Author", username: "quoted",
          avatar: nil, bio: nil, followers: nil, following: nil, available: true),
        text: AttributedString("QUOTE_END"), createdAt: nil, media: [media(4)], card: nil,
        article: nil,
        available: true, deeperQuote: true)
      let value = snapshot(
        media: (0..<4).map { media($0) },
        quote: QuoteRowModel(
          id: quoted.id,
          author: "Quoted Author", text: quoted.text, available: true, exportContent: quoted))
      var assets = PostImageAssets()
      let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
      let colors: [(CGFloat, CGFloat, CGFloat)] = [
        (1, 0, 0), (0, 0, 1), (0, 1, 0), (1, 1, 0), (1, 0, 1),
      ]
      for (index, color) in colors.enumerated() {
        let context = try #require(
          unsafe CGContext(
            data: nil, width: 32, height: 20, bitsPerComponent: 8,
            bytesPerRow: 128, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 20))
        assets.values[index < 4 ? .media(0, index) : .media(1, 0)] = .image(
          try #require(context.makeImage()), stale: false)
      }
      let image = try PostImageRenderer.render(
        value, assets: assets, limits: PostImageExportLimits(),
        colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
        layoutDirection: .leftToRight)
      let context = try #require(
        unsafe CGContext(
          data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width * 4, space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      let bytes = try unsafe #require(context.data).assumingMemoryBound(to: UInt8.self)
      var order: [Int] = []
      var previous: Int?
      for y in 0..<image.height {
        let offset = (y * image.width + image.width / 2) * 4
        let actual = unsafe (bytes[offset], bytes[offset + 1], bytes[offset + 2])
        let color = colors.firstIndex {
          abs(Int(actual.0) - Int($0.0 * 255)) < 8
            && abs(Int(actual.1) - Int($0.1 * 255)) < 8 && abs(Int(actual.2) - Int($0.2 * 255)) < 8
        }
        if let color, color != previous { order.append(color) }
        previous = color
      }
      #expect(order == [0, 1, 2, 3, 4])
      // OCR downsamples a tall five-image export and can read the underscore as an L.
      // Inspect overlapping native-resolution strips; the expected text stays exact.
      var lines: [String] = []
      for top in stride(from: 0, to: image.height, by: 896) {
        let strip = try #require(
          image.cropping(
            to: CGRect(
              x: 0, y: top, width: image.width, height: min(1024, image.height - top))))
        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLanguages = ["en-US"]
        recognition.recognitionLevel = .accurate
        recognition.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: strip).perform([recognition])
        lines += recognition.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
      }
      let text = lines.joined(separator: " ")
      #expect(text.contains("QUOTE_END"), "Rendered text: \(text)")
      #expect(text.contains("Quoted Author"), "Rendered text: \(text)")
      #expect(text.contains("@quoted"), "Rendered text: \(text)")
      #expect(text.contains("Static preview") && text.contains("Video") && text.contains("GIF"))
      #expect(text.contains("Further quoted content"))
      #expect(!text.contains("999"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [ColorScheme.light, .dark]) @MainActor
    func rendererRetainsLongMixedTextAtLargestSizeAndProducesReadablePNG(_ scheme: ColorScheme)
      async throws
    {
      let short = snapshot(
        text:
          "Begin 👩🏽‍💻 中文 العربية https://example.invalid/\(String(repeating: "path", count: 30)) End")
      let long = snapshot(text: String(repeating: "Begin 👩🏽‍💻 中文 العربية\n", count: 12) + "FINAL_END")
      func render(_ value: PostImageSnapshot, size: DynamicTypeSize = .accessibility5) throws
        -> CGImage
      {
        try PostImageRenderer.render(
          value, assets: PostImageAssets(), limits: PostImageExportLimits(),
          colorScheme: scheme, dynamicType: size, locale: Locale(identifier: "zh-Hans"),
          layoutDirection: .rightToLeft)
      }
      let image = try render(long)
      let small = try render(short)
      #expect(image.width == 1080 && image.height > small.height)
      #expect(try render(long, size: .large).height < image.height)
      let png = try await PostImageRenderer.encode(image, maximumBytes: 32 * 1_024 * 1_024)
      let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
      let reread = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
      #expect(reread.width == image.width && reread.height == image.height)
      let bytes = try #require(reread.dataProvider?.data) as Data
      #expect(Set(bytes).count > 32)  // rendered glyph/emoji pixels, not a flat placeholder.
      let recognition = VNRecognizeTextRequest()
      recognition.recognitionLevel = .accurate
      recognition.recognitionLanguages = ["en-US"]
      recognition.usesLanguageCorrection = false
      try VNImageRequestHandler(cgImage: image).perform([recognition])
      let words =
        recognition.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        ?? ""
      #expect(words.contains("FINAL_END"))  // final body glyphs survived the bitmap layout.
      #expect(throws: PostImageExportFailure.tooMuchContent) {
        try PostImageRenderer.render(
          long, assets: PostImageAssets(), limits: PostImageExportLimits(maximumPixels: 1000),
          colorScheme: scheme, dynamicType: .accessibility5, locale: Locale(identifier: "en"),
          layoutDirection: .leftToRight)
      }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func regeneratedModelDiscardsOlderResultAndOldActivityCannotCloseCurrentFile() async throws {
      let slow = ExportImages(try loaded())
      await slow.hold()
      var started = await slow.started().makeAsyncIterator()
      let model = PostImageExportModel()
      func generate(_ images: ExportImages) {
        model.generate(
          snapshot(media: [media(0)]), images: images, environment: environment,
          colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
          layoutDirection: .leftToRight)
      }
      generate(slow)
      #expect(await started.next() == 1)
      generate(ExportImages(try loaded()))
      while model.preparing { await Task.yield() }
      let png = try #require(model.artifact?.png)
      await slow.complete(1)
      await Task.yield()
      #expect(model.artifact?.png == png && model.failure == nil)
      #expect(!model.canRegenerate)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer {
        model.cancel()
        try? FileManager.default.removeItem(at: root)
      }
      let saver = MediaSaver(
        downloader: UnusedExportFiles(), library: RefusingExportPhotos(), directory: root)
      model.save(snapshot(), saver: saver)
      while model.saving { await Task.yield() }
      #expect(model.saveFailure == .notAllowed && model.artifact?.png == png)
      #expect(!model.canRegenerate)
      model.share(snapshot(), saver: saver)
      while model.sharing { await Task.yield() }
      let first = try #require(model.file)
      model.shareFinished(first.id)
      #expect(!FileManager.default.fileExists(atPath: first.url.path))
      model.share(snapshot(), saver: saver)
      while model.sharing { await Task.yield() }
      let current = try #require(model.file)
      model.shareFinished(first.id)
      #expect(
        model.file?.id == current.id && FileManager.default.fileExists(atPath: current.url.path))
      model.shareFinished(current.id)
      #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func posterStylesBilingualTranslationFullArticleAndQRCodeRenderDeterministically() throws {
      let fullArticle = ArticlePreview(
        id: "article-full", title: "Full Article Heading", preview: "Summary ignored",
        body: ArticleBody(
          blocks: [
            ArticleBlock(
              id: "b1", kind: .paragraph,
              text: TextDocument(
                rawText: "ARTICLE_FULL_BODY_PARAGRAPH", textRevision: "1",
                indexUnit: .unicodeScalar),
              media: [], sources: [])
          ], cover: nil), readingStatus: .full)
      let row = PostRowModel(
        id: PostIdentity(postID: "post"), owner: owner, revision: 9,
        author: UserRowModel(
          id: UserIdentity(userID: "author"), name: "Author Name", username: "author",
          avatar: nil, bio: nil, followers: nil, following: nil, available: true),
        text: AttributedString("SOURCE_POST_BODY"), createdAt: nil, counts: [.likes: 42],
        media: [], quote: nil, repostedBy: nil, article: fullArticle, available: true,
        viewer: [:])
      let value = PostImageSnapshot(
        row,
        translation: PostImageTranslation(text: "TRANSLATED_POST_BODY", sourceLanguage: "ja"))
      #expect(value.hasTranslation)
      #expect(
        value.characterCount(includesTranslation: true)
          > value.characterCount(includesTranslation: false))

      let qrDetector = try #require(
        CIDetector(
          ofType: CIDetectorTypeQRCode,
          context: CIContext(options: [.useSoftwareRenderer: true]),
          options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
      let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
      var backgroundLuminance: [PostImageStyle: Int] = [:]

      for style in [PostImageStyle.light, .dark, .paper] {
        let image = try PostImageRenderer.render(
          value, assets: PostImageAssets(), limits: PostImageExportLimits(),
          colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
          layoutDirection: .leftToRight,
          options: PostImageRenderOptions(
            style: style, includesTranslation: true, showsQRCode: true))

        // Verify offline QR code decodes back to the exact canonical post URL on every theme.
        let features = qrDetector.features(in: CIImage(cgImage: image))
        let payloads = features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        #expect(payloads.contains("https://x.com/author/status/post"))

        // Sample top-left margin pixel to verify distinct theme backgrounds.
        // The context draws into `pixel` after it is created, so it must live inside the
        // buffer's scope; `&pixel` is valid only for the initializer call itself.
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
          let sample = try #require(
            unsafe CGContext(
              data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
          if let corner = image.cropping(to: CGRect(x: 4, y: 4, width: 1, height: 1)) {
            sample.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
          }
        }
        backgroundLuminance[style] = Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])

        if style == .paper {
          // Warm off-white paper has R > G > B and sits below pure white.
          #expect(pixel[0] >= pixel[1] && pixel[1] >= pixel[2] && pixel[2] < 252)
          let recognition = VNRecognizeTextRequest()
          recognition.recognitionLanguages = ["en-US"]
          recognition.recognitionLevel = .accurate
          recognition.usesLanguageCorrection = false
          try VNImageRequestHandler(cgImage: image).perform([recognition])
          let text =
            recognition.results?.compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ") ?? ""
          #expect(text.contains("SOURCE_POST_BODY"))
          #expect(text.contains("TRANSLATED_POST_BODY"))
          #expect(text.contains("ARTICLE_FULL_BODY_PARAGRAPH"))
          #expect(!text.contains("Article preview only"))
          #expect(!text.contains("42"))
        }
      }
      #expect((backgroundLuminance[.dark] ?? 999) < 80)
      #expect((backgroundLuminance[.light] ?? 0) > (backgroundLuminance[.paper] ?? 999))

      // Turning off translation omits translated text from the rendered poster.
      let withoutTranslation = try PostImageRenderer.render(
        value, assets: PostImageAssets(), limits: PostImageExportLimits(),
        colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
        layoutDirection: .leftToRight,
        options: PostImageRenderOptions(
          style: .light, includesTranslation: false, showsQRCode: false))
      let recognition = VNRecognizeTextRequest()
      recognition.recognitionLanguages = ["en-US"]
      recognition.recognitionLevel = .accurate
      recognition.usesLanguageCorrection = false
      try VNImageRequestHandler(cgImage: withoutTranslation).perform([recognition])
      let plainText =
        recognition.results?.compactMap { $0.topCandidates(1).first?.string }
        .joined(separator: " ") ?? ""
      #expect(plainText.contains("SOURCE_POST_BODY"))
      #expect(!plainText.contains("TRANSLATED_POST_BODY"))
    }
  #endif
}

#if canImport(UIKit)
  import RoostNetworking
  private struct UnusedExportFiles: FileDownloading {
    func download(_ url: URL, to destination: URL, maximumBytes: Int64) throws -> DownloadedFile {
      Issue.record("PNG export must not download again")
      throw MediaSaveFailure.downloadFailed
    }
  }
  private struct RefusingExportPhotos: PhotoLibrarySaving {
    func authorization() async -> PhotoSaveAuthorization { .denied }
    func requestAuthorization() async -> PhotoSaveAuthorization {
      Issue.record("Known refusal must not prompt")
      return .denied
    }
    func save(_ file: URL, as kind: MediaSaveKind) async throws {
      Issue.record("Refused library must not save")
      throw MediaSaveFailure.notAllowed
    }
  }
#endif
