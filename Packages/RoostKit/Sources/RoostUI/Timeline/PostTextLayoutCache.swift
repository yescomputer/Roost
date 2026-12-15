import CoreGraphics
import Foundation

#if canImport(UIKit)
  import UIKit
#endif

/// Bounded main-actor LRU cache for `PostTextLayout`, preventing redundant TextKit layout on
/// scroll-back and cell reuse, with automatic trimming under iOS memory pressure.
@MainActor final class PostTextLayoutCache {
  static let shared = PostTextLayoutCache(capacity: 512)

  private struct Entry {
    let layout: PostTextLayout
    var lastAccess: UInt64
  }

  private let capacity: Int
  private var entries: [PostTextLayoutKey: Entry] = [:]
  private var clock: UInt64 = 0
  private(set) var layoutComputeCount = 0
  private(set) var cacheHitCount = 0
  #if canImport(UIKit)
    private var memoryWarningObserver: (any NSObjectProtocol)?
  #endif

  init(capacity: Int = 512) {
    self.capacity = max(16, capacity)
    #if canImport(UIKit)
      memoryWarningObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.trimToHalfCapacity()
        }
      }
    #endif
  }

  isolated deinit {
    #if canImport(UIKit)
      if let observer = memoryWarningObserver {
        NotificationCenter.default.removeObserver(observer)
      }
    #endif
  }

  func layout(
    attributed: AttributedString,
    width: CGFloat,
    fontSize: CGFloat,
    lineSpacing: CGFloat,
    lineLimit: Int?,
    defaultRightToLeft: Bool,
    tailMetrics: PostBodyTail.Metrics?
  ) -> PostTextLayout {
    let (plain, runs) = PostTextAttributedStringBuilder.extract(attributed)
    let key = PostTextLayoutKey(
      plainText: plain,
      runs: runs,
      width: width,
      fontSize: fontSize,
      lineSpacing: lineSpacing,
      lineLimit: lineLimit,
      defaultRightToLeft: defaultRightToLeft,
      tailMetrics: tailMetrics)
    return layout(for: key)
  }

  func layout(for key: PostTextLayoutKey) -> PostTextLayout {
    clock &+= 1
    if var existing = entries[key] {
      existing.lastAccess = clock
      entries[key] = existing
      cacheHitCount += 1
      return existing.layout
    }
    let created = PostTextLayout(key: key)
    layoutComputeCount += 1
    entries[key] = Entry(layout: created, lastAccess: clock)
    if entries.count > capacity {
      evictOldest(targetCount: capacity * 3 / 4)
    }
    return created
  }

  func resetStats() {
    layoutComputeCount = 0
    cacheHitCount = 0
  }

  func clear() {
    entries.removeAll(keepingCapacity: false)
  }

  private func trimToHalfCapacity() {
    evictOldest(targetCount: capacity / 2)
  }

  private func evictOldest(targetCount: Int) {
    guard entries.count > targetCount else { return }
    let sortedKeys = entries.sorted { $0.value.lastAccess < $1.value.lastAccess }
    let removeCount = entries.count - targetCount
    for item in sortedKeys.prefix(removeCount) {
      entries.removeValue(forKey: item.key)
    }
  }
}
