#if DEBUG
  import CoreGraphics
  public import Foundation
  import ImageIO
  public import RoostDomain
  public import RoostIdentity
  public import RoostMedia
  public import RoostNetworking
  import RoostPlatform
  import RoostText
  import UniformTypeIdentifiers

  #if canImport(UIKit)
    import QuartzCore
    import UIKit
    import os
  #endif

  /// Deterministic 300-row synthetic home timeline fixture shared by the opt-in scroll cost
  /// benchmark (`RoostTests/TimelineScrollBenchmarkTests.swift`) and the `--roost-scroll-bench-profile`
  /// Time Profiler launch driver.
  ///
  /// Row composition across 14 cycles of 20 slots (280 entries, 294 timeline units <= 300 window):
  /// - Plain text posts (EN / CJK / RTL / links / mentions / hashtags / emoji): 7/20 (35%, 98)
  /// - Long collapsible posts (>10 lines, triggering Show more & tail truncation): 3/20 (15%, 42)
  /// - Posts with quote cards (short quote, long collapsible quote, quote+media): 3/20 (15%, 42)
  /// - Single-photo posts: 2/20 (10%, 28)
  /// - Multi-photo carousel posts (3 photos each): 1/20 (5%, 14)
  /// - Video / animated GIF posts: 1/20 (5%, 14)
  /// - Reposts: 1/20 (5%, 14)
  /// - Thread / conversation modules (2 connected posts): 1/20 (5%, 14 entries / 28 posts)
  /// - Notification rows (single like, grouped repost, system): 1/20 (5%, 14)
  public nonisolated enum SyntheticScrollBenchmark {
    public static let rowCount = 280
    public static let stepSize: CGFloat = 300
    private static let referenceTimestamp: TimeInterval = 1_760_000_000

    public static func makeEntries(query: QueryIdentity) -> ([TimelineEntry], EntityDelta) {
      var users: [UserPatch] = []
      var posts: [PostPatch] = []
      var entries: [TimelineEntry] = []
      entries.reserveCapacity(rowCount)

      let authorCount = 12
      let fetchedAt = Date(timeIntervalSince1970: referenceTimestamp)
      let authorNames = [
        "Alice Lin", "Kenji Sato", "Nadia Mansour", "David Park", "Clara Novak", "Omar Haddad",
        "Mei Chen", "Lucas Meyer", "Sofia Rossi", "Hana Kim", "Tariq Al-Sayed", "Noah Brooks",
      ]
      for idx in 0..<authorCount {
        let uid = UserIdentity(userID: "bench-user-\(idx)")
        var user = UserPatch(id: uid, fetchedAt: fetchedAt)
        user.name = .value(authorNames[idx])
        user.username = .value("bench_author_\(idx)")
        user.verified = .value(idx % 3 == 0)
        user.avatarURL = .value(
          URL(string: "https://pbs.twimg.com/profile_images/SYNTHETIC_bench_avatar_\(idx).jpg")!)
        users.append(user)
      }

      func userID(_ index: Int) -> UserIdentity {
        UserIdentity(userID: "bench-user-\(index % authorCount)")
      }

      func makeDocument(rawText: String, revision: String, withEntities: Bool = true)
        -> TextDocument
      {
        guard withEntities else {
          return TextDocument(rawText: rawText, textRevision: revision, indexUnit: .utf16)
        }
        var entities: [TextEntity] = []
        let ns = rawText as NSString
        let urlRange = ns.range(of: "https://example.invalid/post")
        if urlRange.location != NSNotFound {
          entities.append(
            TextEntity(
              range: TextOffsets(urlRange.location, urlRange.location + urlRange.length),
              kind: .url, textRevision: revision,
              rawURL: "https://example.invalid/post",
              expandedURL: "https://example.invalid/post",
              display: "example.invalid/post"))
        }
        let mentionRange = ns.range(of: "@bench_author_1")
        if mentionRange.location != NSNotFound {
          let mentionOffsets = TextOffsets(
            mentionRange.location, mentionRange.location + mentionRange.length)
          entities.append(
            TextEntity(
              range: mentionOffsets,
              kind: .mention, textRevision: revision, value: "bench_author_1",
              targetID: "bench-user-1"))
        }
        let hashtagRange = ns.range(of: "#RoostBench")
        if hashtagRange.location != NSNotFound {
          let hashtagOffsets = TextOffsets(
            hashtagRange.location, hashtagRange.location + hashtagRange.length)
          entities.append(
            TextEntity(
              range: hashtagOffsets,
              kind: .hashtag, textRevision: revision, value: "RoostBench"))
        }
        return TextDocument(
          rawText: rawText, textRevision: revision, indexUnit: .utf16, entities: entities)
      }

      func makePhoto(id: String, width: Int, height: Int, alt: String) -> Media {
        Media(
          id: .remote(id), kind: .image,
          previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_\(id).jpg")!,
          alt: alt, width: width, height: height, durationMilliseconds: nil, variants: [])
      }

      func makeVideo(id: String, isGIF: Bool) -> Media {
        Media(
          id: .remote(id), kind: isGIF ? .animatedGIF : .video,
          previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_\(id).jpg")!,
          alt: isGIF ? "Synthetic benchmark GIF" : "Synthetic benchmark video",
          width: 1280, height: 720, durationMilliseconds: isGIF ? nil : 18_000,
          variants: [
            MediaVariant(
              url: URL(string: "https://video.twimg.com/ext_tw_video/SYNTHETIC_\(id).mp4")!,
              contentType: "video/mp4", bitrate: 832_000)
          ])
      }

      func basePost(
        id: String, authorIndex: Int, text: String, minutesAgo: Int, index: Int,
        withEntities: Bool = true
      ) -> PostPatch {
        let postID = PostIdentity(postID: id)
        var patch = PostPatch(id: postID)
        patch.author = .value(userID(authorIndex))
        patch.createdAt = .value(
          Date(timeIntervalSince1970: referenceTimestamp - Double(minutesAgo * 60)))
        patch.content = .value(
          .plain(makeDocument(rawText: text, revision: "rev-\(id)", withEntities: withEntities)))
        patch.counts[.replies] = .value(2 + (index % 17))
        patch.counts[.reposts] = .value(5 + (index % 29))
        patch.counts[.likes] = .value(40 + (index * 7) % 900)
        patch.counts[.views] = .value(1_200 + index * 37)
        patch.translatable = .value(index % 4 == 0)
        return patch
      }

      for index in 0..<rowCount {
        let slot = index % 20
        let cycle = index / 20
        let sortIndex = String(900_000 - index)
        let entryID = EntryIdentity(query: query, entryID: "bench-entry-\(index)")
        let postID = PostIdentity(postID: "bench-post-\(index)")

        switch slot {
        case 0, 2, 6, 8, 11, 14, 17:
          // Plain text posts (varied scripts: EN, CJK, RTL, links, mentions, hashtags, emoji)
          let body: String
          switch slot {
          case 0:
            body =
              "Quick status note #\(index) with @bench_author_1 and https://example.invalid/post for #RoostBench checking link wrapping and inline metrics. 🐦👩‍💻"
          case 2:
            body =
              "第 \(index) 条中文短帖：排版行距与标点挤压测试，包含 @bench_author_1 和 #RoostBench，确保中英文混排清晰稳定。"
          case 6:
            body =
              "تحديث تجريبي رقم \(index) للنص العربي من اليمين إلى اليسار مع #RoostBench للتحقق من محاذاة الفقرات واتجاه القراءة."
          case 8:
            body =
              "Medium two-paragraph update \(index).\nSecond line keeps realistic reading rhythm across standard timeline cells with https://example.invalid/post included."
          case 11:
            body =
              "短い日本語のテスト投稿 \(index) です。文字組みと行間を確認します。https://example.invalid/post #RoostBench"
          case 14:
            body =
              "Short note \(index): testing baseline row height with minimal text and emojis 🏔️✨🚀."
          default:
            body =
              "Observation #\(index): comparing cell configuration, self-sizing, and body text layout across scroll passes with @bench_author_1."
          }
          posts.append(
            basePost(
              id: postID.postID, authorIndex: index, text: body, minutesAgo: index + 1,
              index: index))
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.post(.present(postID), repost: nil))))

        case 1, 9, 15:
          // Long collapsible posts (>10 lines -> triggers Show more & tail truncation)
          let longText: String
          if slot == 1 {
            longText =
              "Long engineering note #\(index) referencing @bench_author_1 and https://example.invalid/post #RoostBench.\n"
              + (1...14).map { line in
                "Paragraph line \(line) of post \(index): deterministic long text ensuring the body exceeds the ten-line collapse limit so tail truncation runs."
              }.joined(separator: "\n")
          } else if slot == 9 {
            longText =
              "长文折叠基准帖 #\(index)（包含 #RoostBench 与链接 https://example.invalid/post ）：\n"
              + (1...13).map { line in
                "第 \(line) 行中文长正文内容，用于测量折叠后的行数截断、省略号和“显示更多”在行尾的排布与高度计算开销。"
              }.joined(separator: "\n")
          } else {
            longText =
              "منشور طويل تجريبي رقم \(index) للتحقق من طي النص العربي في خط الزمن:\n"
              + (1...13).map { line in
                "السطر رقم \(line) في المنشور الطويل لاختبار القص عند نهاية السطر الأخير وزر عرض المزيد بالاتجاه الصحيح."
              }.joined(separator: "\n")
          }
          posts.append(
            basePost(
              id: postID.postID, authorIndex: index, text: longText, minutesAgo: index + 2,
              index: index))
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.post(.present(postID), repost: nil))))

        case 3, 10, 16:
          // Posts with quote cards (short quote, long collapsible quote, long quote with media)
          let quotedID = PostIdentity(postID: "bench-quoted-\(index)")
          let quoteText: String
          if slot == 3 {
            quoteText =
              "Concise quoted post \(index) with https://example.invalid/post and #RoostBench."
          } else if slot == 10 {
            quoteText =
              "Long quoted post #\(index) that exceeds four lines:\n"
              + (1...7).map { line in
                "Quoted detail line \(line) exercising independent quote collapse and Show more layout."
              }.joined(separator: "\n")
          } else {
            quoteText =
              "带配图的较长引用帖 #\(index)：\n"
              + (1...6).map { line in
                "引用正文第 \(line) 行，用于验证侧边缩略图扣减列宽后的换行、折叠与省略号位置。"
              }.joined(separator: "\n")
          }
          var quoted = basePost(
            id: quotedID.postID, authorIndex: index + 3, text: quoteText,
            minutesAgo: index + 30, index: index + 3)
          if slot == 16 {
            let media = makePhoto(
              id: "qmedia-\(cycle)", width: 800, height: 600, alt: "Quoted media \(index)")
            quoted.media = .value([media])
          }
          posts.append(quoted)

          var outer = basePost(
            id: postID.postID, authorIndex: index,
            text: "Sharing context on quoted item #\(index) with @bench_author_1 #RoostBench.",
            minutesAgo: index + 3, index: index)
          outer.quote = .value(.present(quotedID))
          posts.append(outer)
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.post(.present(postID), repost: nil))))

        case 4, 13:
          // Single-photo posts
          var patch = basePost(
            id: postID.postID, authorIndex: index,
            text: "Single photo post #\(index) testing media tile sizing and caption layout. 📷",
            minutesAgo: index + 4, index: index)
          let isPortrait = slot == 13
          patch.media = .value([
            makePhoto(
              id: "single-\(index)", width: isPortrait ? 900 : 1600,
              height: isPortrait ? 1200 : 1000, alt: "Photo \(index)")
          ])
          posts.append(patch)
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.post(.present(postID), repost: nil))))

        case 5:
          // Multi-photo carousel post (3 photos)
          var patch = basePost(
            id: postID.postID, authorIndex: index,
            text: "Carousel post #\(index) with three photos testing horizontal media paging. 🖼️",
            minutesAgo: index + 5, index: index)
          patch.media = .value([
            makePhoto(id: "car-\(index)-0", width: 1600, height: 1200, alt: "Carousel 1"),
            makePhoto(id: "car-\(index)-1", width: 1000, height: 1500, alt: "Carousel 2"),
            makePhoto(id: "car-\(index)-2", width: 1200, height: 1200, alt: "Carousel 3"),
          ])
          posts.append(patch)
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.post(.present(postID), repost: nil))))

        case 7:
          // Video / GIF post
          let isGIF = cycle.isMultiple(of: 2)
          var patch = basePost(
            id: postID.postID, authorIndex: index,
            text: isGIF
              ? "Animated GIF post #\(index) for inline media tile evaluation."
              : "Video post #\(index) for inline playback tile and visibility tracking.",
            minutesAgo: index + 6, index: index)
          patch.media = .value([makeVideo(id: "vid-\(index)", isGIF: isGIF)])
          posts.append(patch)
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.post(.present(postID), repost: nil))))

        case 12:
          // Repost
          let originalID = PostIdentity(postID: "bench-repost-orig-\(index)")
          let outerID = PostIdentity(postID: "bench-repost-outer-\(index)")
          posts.append(
            basePost(
              id: originalID.postID, authorIndex: index + 5,
              text:
                "Original post #\(index) reposted into the feed with https://example.invalid/post and #RoostBench.",
              minutesAgo: index + 45, index: index))
          let repost = RepostContext(
            outerPost: outerID, actor: userID(index + 1), original: .present(originalID))
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.post(.present(originalID), repost: repost))))

        case 18:
          // Thread / conversation module (2 connected posts)
          let rootID = PostIdentity(postID: "bench-thread-\(index)-a")
          let replyID = PostIdentity(postID: "bench-thread-\(index)-b")
          var root = basePost(
            id: rootID.postID, authorIndex: index,
            text:
              "Thread part 1 (#\(index)): opening context before the follow-up reply in the same module.",
            minutesAgo: index + 20, index: index)
          root.conversation = .value(rootID)
          var reply = basePost(
            id: replyID.postID, authorIndex: index,
            text:
              "Thread part 2 (#\(index)): follow-up with @bench_author_1 and https://example.invalid/post.\nSecond line of the thread reply to verify vertical connector height.",
            minutesAgo: index + 18, index: index + 1)
          reply.conversation = .value(rootID)
          reply.replyTo = .value(rootID)
          posts.append(root)
          posts.append(reply)
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .module([
                TimelineModuleItem(
                  id: "thread-\(index)-a", content: .post(.present(rootID), repost: nil)),
                TimelineModuleItem(
                  id: "thread-\(index)-b", content: .post(.present(replyID), repost: nil)),
              ])))

        default:
          // Slot 19: Notification rows (single like, grouped repost, system)
          let targetPostID = PostIdentity(postID: "bench-notif-target-\(index)")
          posts.append(
            basePost(
              id: targetPostID.postID, authorIndex: index,
              text: "Context post for notification row #\(index).",
              minutesAgo: index + 60, index: index, withEntities: false))
          let notifKind = cycle % 3
          let icon: String
          let actors: [UserIdentity]?
          let message: String
          if notifKind == 0 {
            icon = "heart_icon"
            actors = [userID(index + 1)]
            message = "\(authorNames[(index + 1) % authorCount]) liked your post"
          } else if notifKind == 1 {
            icon = "retweet_icon"
            actors = [userID(index + 1), userID(index + 2), userID(index + 3)]
            message = "\(authorNames[(index + 1) % authorCount]) and 2 others reposted your post"
          } else {
            icon = "report_icon"
            actors = []
            message = "Synthetic system notification #\(index) for benchmark coverage."
          }
          let notification = TimelineNotification(
            id: "bench-notif-\(index)",
            icon: icon,
            message: TextDocument(
              rawText: message, textRevision: "notif-rev-\(index)", indexUnit: .utf16),
            targets: notifKind == 2 ? [] : [.present(targetPostID)],
            actors: actors,
            createdAt: Date(timeIntervalSince1970: referenceTimestamp - Double(index * 120)),
            url: notifKind == 2 ? URL(string: "https://example.invalid/notice") : nil)
          entries.append(
            TimelineEntry(
              id: entryID, sortIndex: sortIndex,
              content: .item(.notification(notification))))
        }
      }

      var delta = EntityDelta()
      delta.users = users
      delta.posts = posts
      return (entries, delta)
    }

    public static func makeDecodedImage(width: Int, height: Int, seed: Int) -> DecodedImage? {
      guard
        let context = unsafe CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      let r = CGFloat((seed * 53) % 180 + 40) / 255.0
      let g = CGFloat((seed * 97) % 180 + 40) / 255.0
      let b = CGFloat((seed * 131) % 180 + 40) / 255.0
      context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
      guard let image = context.makeImage() else { return nil }
      return try? DecodedImage(
        image: image, sourceWidth: width, sourceHeight: height,
        requestedMaximumDimension: max(width, height))
    }

    public static func makePNGData(width: Int, height: Int, seed: Int) -> Data? {
      guard let decoded = makeDecodedImage(width: width, height: height, seed: seed) else {
        return nil
      }
      let data = NSMutableData()
      guard
        let destination = CGImageDestinationCreateWithData(
          data, UTType.png.identifier as CFString, 1, nil)
      else { return nil }
      CGImageDestinationAddImage(destination, decoded.image, nil)
      guard CGImageDestinationFinalize(destination) else { return nil }
      return data as Data
    }
  }

  /// Deterministic in-memory `TimelineDataSource` serving `SyntheticScrollBenchmark.makeEntries`.
  public actor SyntheticScrollBenchmarkSource: TimelineDataSource {
    public init() {}

    public func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
      let (entries, delta) = SyntheticScrollBenchmark.makeEntries(query: ticket.binding.query)
      let batch = NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction,
          instructions: [.clear, .add(entries), .terminate(.append)]),
        issues: [])
      let lease = RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation)
      return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
    }

    public func validate(_ lease: RequestLease) {}
    public func release(_ lease: RequestLease) {}
  }

  /// Deterministic zero-network `ImageLoading` returning pre-rendered local bitmaps immediately.
  public actor SyntheticScrollBenchmarkImages: ImageLoading {
    private let avatar: DecodedImage?
    private let landscape: DecodedImage?
    private let portrait: DecodedImage?

    public init() {
      avatar = SyntheticScrollBenchmark.makeDecodedImage(width: 80, height: 80, seed: 1)
      landscape = SyntheticScrollBenchmark.makeDecodedImage(width: 320, height: 200, seed: 2)
      portrait = SyntheticScrollBenchmark.makeDecodedImage(width: 240, height: 320, seed: 3)
    }

    public func validateAccess(_ access: ImageAccess) {}

    public func preview(_ request: ImageRequest) -> LoadedImage? {
      resolved(for: request)
    }

    public func load(_ request: ImageRequest) throws -> LoadedImage {
      guard let image = resolved(for: request) else { throw ImageLoadError.unavailable }
      return image
    }

    public func load(_ request: ImageRequest, afterPreviewMiss: Bool) throws -> LoadedImage {
      try load(request)
    }

    private func resolved(for request: ImageRequest) -> LoadedImage? {
      guard let candidate = request.resource.candidate(for: request.identity.quality) else {
        return nil
      }
      let path = candidate.url.path
      let decoded: DecodedImage?
      if path.contains("avatar") {
        decoded = avatar
      } else if path.contains("single-13") || path.contains("-1.") {
        decoded = portrait
      } else {
        decoded = landscape
      }
      guard let decoded else { return nil }
      return LoadedImage(decoded: decoded, candidate: candidate, source: .memory)
    }
  }

  /// Deterministic in-memory `HTTPTransport` for Time Profiler launches of the benchmark app.
  public nonisolated struct SyntheticScrollBenchmarkImageTransport: HTTPTransport {
    private let avatarPNG: Data
    private let mediaPNG: Data

    public init() {
      avatarPNG = SyntheticScrollBenchmark.makePNGData(width: 80, height: 80, seed: 1) ?? Data()
      mediaPNG = SyntheticScrollBenchmark.makePNGData(width: 320, height: 200, seed: 2) ?? Data()
    }

    public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      guard let url = request.url, url.host?.lowercased() == "pbs.twimg.com",
        url.path.contains("SYNTHETIC_")
      else { throw URLError(.cannotFindHost) }
      let body = url.path.contains("profile_images") ? avatarPNG : mediaPNG
      guard !body.isEmpty, body.count <= maximumBytes else { throw TransportError.responseTooLarge }
      return NetworkResponse(
        url: url, status: 200, headers: ["content-type": "image/png"], body: body)
    }
  }

  #if canImport(UIKit)
    /// Debug-only programmatic scroll driver triggered by `--roost-scroll-bench-profile` so
    /// `xcrun xctrace record --template "Time Profiler" --launch` profiles the exact same 300-row
    /// down + up scroll workload as `TimelineScrollBenchmarkTests`, bracketed by `os_signpost`
    /// intervals `ScrollBenchDown` and `ScrollBenchUp`.
    @MainActor final class ScrollBenchmarkLaunchDriver {
      private static var shared: ScrollBenchmarkLaunchDriver?
      private var task: Task<Void, Never>?

      static func start() {
        guard shared == nil else { return }
        let driver = ScrollBenchmarkLaunchDriver()
        shared = driver
        driver.run()
      }

      private func run() {
        let signposter = OSSignposter(subsystem: "yes.computer.roost", category: "scroll-bench")
        let logger = Logger(subsystem: "yes.computer.roost", category: "scroll-bench")
        task = Task { @MainActor in
          guard let cv = await waitForPopulatedCollectionView() else {
            logger.error("ScrollBench: timed out waiting for 300-row timeline collection view")
            exit(1)
          }
          try? await Task.sleep(for: .milliseconds(400))
          cv.layoutIfNeeded()
          await nextFrame()

          let topOffset = -cv.adjustedContentInset.top
          cv.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
          cv.layoutIfNeeded()
          await nextFrame()

          // Pass 1: First scroll down (unmeasured heights)
          let downState = signposter.beginInterval("ScrollBenchDown")
          let downStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
          var downSteps = 0
          var currentY = topOffset
          while downSteps < 500 {
            let maxY = max(
              topOffset,
              cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            if currentY >= maxY - 1.0 && downSteps > 0 { break }
            currentY = min(currentY + SyntheticScrollBenchmark.stepSize, maxY)
            cv.setContentOffset(CGPoint(x: 0, y: currentY), animated: false)
            cv.layoutIfNeeded()
            await nextFrame()
            downSteps += 1
          }
          let downCPUMs =
            Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - downStart) / 1_000_000.0
          signposter.endInterval("ScrollBenchDown", downState)

          try? await Task.sleep(for: .milliseconds(500))

          // Pass 2: Scroll back up (measured heights cached, cell reuse)
          let upState = signposter.beginInterval("ScrollBenchUp")
          let upStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
          var upSteps = 0
          while upSteps < 500 {
            if currentY <= topOffset + 1.0 && upSteps > 0 { break }
            currentY = max(currentY - SyntheticScrollBenchmark.stepSize, topOffset)
            cv.setContentOffset(CGPoint(x: 0, y: currentY), animated: false)
            cv.layoutIfNeeded()
            await nextFrame()
            upSteps += 1
          }
          let upCPUMs =
            Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - upStart) / 1_000_000.0
          signposter.endInterval("ScrollBenchUp", upState)

          logger.notice(
            "ScrollBench complete: downSteps=\(downSteps) downCPUMs=\(downCPUMs, format: .fixed(precision: 1)) upSteps=\(upSteps) upCPUMs=\(upCPUMs, format: .fixed(precision: 1)) contentH=\(Int(cv.contentSize.height))"
          )
          try? await Task.sleep(for: .milliseconds(300))
          exit(0)
        }
      }

      private func waitForPopulatedCollectionView() async -> UICollectionView? {
        let deadline = ContinuousClock.now + .seconds(25)
        while ContinuousClock.now < deadline {
          for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where !window.isHidden {
              if let cv = findTimelineCollectionView(in: window),
                cv.numberOfSections > 0,
                cv.numberOfItems(inSection: 0) >= SyntheticScrollBenchmark.rowCount,
                !cv.visibleCells.isEmpty
              {
                return cv
              }
            }
          }
          try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
      }

      private func findTimelineCollectionView(in view: UIView) -> UICollectionView? {
        if let cv = view as? UICollectionView, !cv.isHidden, cv.superview != nil,
          cv.accessibilityIdentifier == "timeline-page"
        {
          return cv
        }
        for subview in view.subviews {
          if let found = findTimelineCollectionView(in: subview) { return found }
        }
        return nil
      }

      private func nextFrame() async {
        await withCheckedContinuation { continuation in
          let waiter = FrameWaiter(continuation: continuation)
          waiter.start()
        }
      }

      @MainActor private final class FrameWaiter: NSObject {
        private var continuation: CheckedContinuation<Void, Never>?
        private var link: CADisplayLink?
        private var retainedSelf: FrameWaiter?

        init(continuation: CheckedContinuation<Void, Never>) {
          self.continuation = continuation
        }

        func start() {
          retainedSelf = self
          let displayLink = CADisplayLink(target: self, selector: #selector(fired))
          displayLink.add(to: .main, forMode: .common)
          link = displayLink
        }

        @objc private func fired() {
          link?.invalidate()
          link = nil
          let cont = continuation
          continuation = nil
          retainedSelf = nil
          cont?.resume()
        }
      }
    }
  #endif
#endif
