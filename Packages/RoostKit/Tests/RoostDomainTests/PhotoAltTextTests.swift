import RoostDomain
import Testing

struct PhotoAltTextTests {
  @Test func descriptionsHaveTheirOwnBudgetAndPreserveMeaningfulWhitespace() {
    #expect(PhotoAltText.normalized(" \n\t") == nil)
    #expect(PhotoAltText.normalized("  一座桥\nA bridge  ") == "  一座桥\nA bridge  ")
    #expect(PhotoAltText.remaining(String(repeating: "字", count: 1_000)) == 0)
    #expect(PhotoAltText.remaining(String(repeating: "🐦", count: 500)) == 0)
    #expect(PhotoAltText.remaining(String(repeating: "🐦", count: 500) + "a") == -1)
    #expect(PhotoAltText.supports("image/heic"))
    #expect(!PhotoAltText.supports("image/gif"))
    #expect(!PhotoAltText.supports("video/mp4"))
  }
}
