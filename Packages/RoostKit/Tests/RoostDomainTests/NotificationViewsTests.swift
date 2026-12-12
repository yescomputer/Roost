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

  @Test func incrementalViewingMatchesFullEncodingWithEscapesNewlinesAndUnicode() throws {
    let tricky = [
      #"a","b"#,
      #"c\"d\\"#,
      "https://x.com/i/status/42",
      "line1\nline2\t\r\u{0001}\u{001F}",
      "👩‍👩‍👧‍👦🎉",
      "通知测试",
    ]

    // Incremental appends from empty match fresh full JSONEncoder output byte-for-byte.
    var incremental = try #require(NotificationViews([]))
    var expectedIDs: [String] = []
    for entry in tricky {
      incremental = incremental.viewing([entry])
      expectedIDs.append(entry)
      let fresh = try #require(NotificationViews(expectedIDs))
      #expect(incremental.ids == fresh.ids)
      #expect(incremental.storedValue == fresh.storedValue)
    }

    // At full capacity with tricky entries at the head, sliding 1-by-1 preserves exact JSON
    // and membership without corrupting quoted commas, backslashes, slashes, or Unicode.
    let padding = (0..<(NotificationViews.maximumCount - tricky.count)).map { "id-\($0)" }
    var full = try #require(NotificationViews(tricky + padding))
    var window = tricky + padding
    let incoming =
      [
        #"tail","1"#,
        "https://x.com/n/2",
        "end\nline\\3",
        "🚀-4",
      ] + (5...25).map { "new-\($0)" }

    for entry in incoming {
      let evicted = window.removeFirst()
      window.append(entry)
      full = full.viewing([entry])
      let fresh = try #require(NotificationViews(window))
      #expect(full.ids == fresh.ids)
      #expect(full.storedValue == fresh.storedValue)
      #expect(!full.contains(evicted))
      #expect(full.contains(entry))
    }

    let roundTripped = try #require(NotificationViews(storedValue: full.storedValue))
    #expect(roundTripped == full)
    #expect(roundTripped.ids == window)
  }

  @Test func nonStandardJSONPreservesRawUntilMutatedThenCanonicalizes() throws {
    let cases: [(raw: String, decoded: [String])] = [
      ("[\n  \"n-1\",\n  \"n-2\"\n]", ["n-1", "n-2"]),
      (#"["https://x.com/1","n-2"]"#, ["https://x.com/1", "n-2"]),
      (#"["\u0061","\uD83D\uDE00"]"#, ["a", "😀"]),
    ]

    for (raw, decoded) in cases {
      let views = try #require(NotificationViews(storedValue: raw))
      #expect(views.ids == decoded)
      #expect(views.storedValue == raw)

      // Duplicate viewing preserves non-standard raw representation unchanged.
      let unchanged = views.viewing([decoded[0]])
      #expect(unchanged == views)
      #expect(unchanged.storedValue == raw)

      // First mutation canonicalizes to exact JSONEncoder output.
      let firstNext = views.viewing(["added-1"])
      let expectedFirst = try #require(NotificationViews(decoded + ["added-1"]))
      #expect(firstNext.ids == expectedFirst.ids)
      #expect(firstNext.storedValue == expectedFirst.storedValue)

      // Subsequent mutation reuses the now-canonical segment and stays byte-identical.
      let secondNext = firstNext.viewing(["added-2"])
      let expectedSecond = try #require(NotificationViews(decoded + ["added-1", "added-2"]))
      #expect(secondNext.ids == expectedSecond.ids)
      #expect(secondNext.storedValue == expectedSecond.storedValue)
    }
  }

  @Test func canonicalUnicodeEquivalenceAndBoundaryLimits() throws {
    let nfc = "\u{00E9}"
    let nfd = "e\u{0301}"
    #expect(NotificationViews([nfc, nfd]) == nil)

    let single = try #require(NotificationViews([nfc]))
    let dupNFD = single.viewing([nfd])
    #expect(dupNFD == single)
    #expect(dupNFD.storedValue == single.storedValue)

    let batch = try #require(NotificationViews(["a"])).viewing([nfc, nfd])
    #expect(batch.ids == ["a", nfc])
    #expect(batch.contains(nfd))

    // At capacity, pre-eviction canonical duplicate is ignored until actually evicted.
    let capacityIDs = [nfc] + (1..<NotificationViews.maximumCount).map { "c-\($0)" }
    let full = try #require(NotificationViews(capacityIDs))
    let afterEvict = full.viewing(["fresh", nfd])
    #expect(afterEvict.ids.count == NotificationViews.maximumCount)
    #expect(afterEvict.ids.last == "fresh")
    #expect(!afterEvict.contains(nfc))
    #expect(!afterEvict.contains(nfd))
    let readded = afterEvict.viewing([nfd])
    #expect(readded.ids.last == nfd)
    #expect(readded.contains(nfc))

    // Exact 1024 UTF-8 byte boundary (multi-byte UTF-8) vs 1025 bytes.
    let exact1024 = String(repeating: "中", count: 341) + "a"
    let over1025 = String(repeating: "中", count: 341) + "ab"
    #expect(exact1024.utf8.count == 1024)
    #expect(over1025.utf8.count == 1025)
    let accepted = single.viewing([exact1024])
    #expect(accepted.ids == [nfc, exact1024])
    #expect(single.viewing([over1025]) == single)

    // Over-4096 single-call tail truncation validates only the surviving tail.
    let overLimitValidTail = [""] + (0..<NotificationViews.maximumCount).map { "tail-\($0)" }
    let replaced = single.viewing(overLimitValidTail)
    #expect(replaced.ids.count == NotificationViews.maximumCount)
    #expect(replaced.ids.first == "tail-0")
    #expect(replaced.ids.last == "tail-4095")
    let overLimitInvalidTail = (0..<NotificationViews.maximumCount).map { "ok-\($0)" } + [""]
    #expect(single.viewing(overLimitInvalidTail) == single)

    // Exact 8 MiB (8_388_608 bytes) stored-value boundary on incremental viewing.
    let controlBody = String(repeating: "\u{0001}", count: 1020)
    let nearLimitIDs = (0..<1369).map { "\(1000 + $0)\(controlBody)" }
    let nearLimit = try #require(NotificationViews(nearLimitIDs))
    #expect(nearLimit.storedValue.utf8.count == 8_387_864)

    let exactFit = nearLimit.viewing([String(repeating: "z", count: 741)])
    #expect(exactFit.storedValue.utf8.count == 8_388_608)
    #expect(exactFit.ids.count == 1370)

    let oneByteOver = nearLimit.viewing([String(repeating: "z", count: 742)])
    #expect(oneByteOver == nearLimit)
    #expect(oneByteOver.storedValue == nearLimit.storedValue)
  }
}
