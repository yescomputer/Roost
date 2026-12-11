import Foundation
import RoostDomain
import Testing

struct NotificationViewsTests {
  @Test func viewingNoNewIDsReturnsSelfWithoutReencoding() throws {
    let raw = #"[ "n-1", "n-2" ]"#
    let views = try #require(NotificationViews(storedValue: raw))
    #expect(views.ids == ["n-1", "n-2"])
    #expect(views.storedValue == raw)
    #expect(views == NotificationViews(["n-1", "n-2"]))
    #expect(views.contains("n-1"))
    #expect(views.contains("n-2"))
    #expect(!views.contains("n-3"))

    let unchangedEmpty = views.viewing([])
    #expect(unchangedEmpty == views)
    #expect(unchangedEmpty.storedValue == raw)

    let unchangedDuplicate = views.viewing(["n-1", "n-2", "n-1"])
    #expect(unchangedDuplicate == views)
    #expect(unchangedDuplicate.storedValue == raw)

    // Adding a new ID produces compact encoded JSON containing all three entries in order.
    let expanded = views.viewing(["n-2", "n-3", "n-3"])
    #expect(expanded.ids == ["n-1", "n-2", "n-3"])
    #expect(expanded.contains("n-3"))
    #expect(expanded.storedValue == #"["n-1","n-2","n-3"]"#)
  }

  @Test func viewingAtAndAboveLimitDropsOldestAndUpdatesMembership() throws {
    let initial = (0..<NotificationViews.maximumCount).map { "id-\($0)" }
    let full = try #require(NotificationViews(initial))
    #expect(full.ids.count == NotificationViews.maximumCount)

    // Viewing already-tracked IDs at capacity returns self unchanged.
    let same = full.viewing(["id-0", "id-2048", "id-4095"])
    #expect(same == full)
    #expect(same.storedValue == full.storedValue)

    // Viewing 3 new IDs (with an existing one mixed in) drops the oldest 3 in FIFO order.
    let trimmed = full.viewing(["id-10", "id-4096", "id-4097", "id-4098"])
    #expect(trimmed.ids.count == NotificationViews.maximumCount)
    #expect(trimmed.ids.first == "id-3")
    #expect(trimmed.ids.last == "id-4098")
    #expect(!trimmed.contains("id-0"))
    #expect(!trimmed.contains("id-1"))
    #expect(!trimmed.contains("id-2"))
    #expect(trimmed.contains("id-3"))
    #expect(trimmed.contains("id-4098"))

    // An evicted ID is treated as unseen again and shifts the window by one more.
    let readded = trimmed.viewing(["id-0"])
    #expect(readded.ids.count == NotificationViews.maximumCount)
    #expect(readded.ids.first == "id-4")
    #expect(readded.ids.last == "id-0")
    #expect(!readded.contains("id-3"))
    #expect(readded.contains("id-0"))
  }

  @Test func storedValueRoundTripsStablyAndRejectsInvalidInputs() throws {
    let original = try #require(NotificationViews(["alpha", "beta", "gamma"]))
    let decoded = try #require(NotificationViews(storedValue: original.storedValue))
    #expect(decoded == original)
    #expect(decoded.ids == original.ids)
    #expect(decoded.storedValue == original.storedValue)

    // Invalid inputs are rejected by both initializers and ignored by viewing(_:).
    let oversized = String(repeating: "a", count: 1025)
    #expect(NotificationViews([""]) == nil)
    #expect(NotificationViews(["dup", "dup"]) == nil)
    #expect(NotificationViews([oversized]) == nil)
    #expect(NotificationViews((0...NotificationViews.maximumCount).map { "x-\($0)" }) == nil)
    #expect(NotificationViews(storedValue: "[1]") == nil)
    #expect(NotificationViews(storedValue: #"["dup","dup"]"#) == nil)
    #expect(NotificationViews(storedValue: #"["ok",""]"#) == nil)
    #expect(original.viewing([""]) == original)
    #expect(original.viewing(["delta", oversized]) == original)
  }
}
