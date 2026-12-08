import Foundation
import RoostDomain
import RoostProtocol
import Testing

struct PollResultPreviewTests {
  private func poll(_ counts: [Int?], selected: String? = nil, final: Bool? = false) -> PostPoll {
    PostPoll(
      id: "synthetic-preview",
      choices: counts.enumerated().map {
        .init(id: "choice\($0.offset)", label: "Option", votes: $0.element)
      },
      countsAreFinal: final, selectedChoiceID: selected, selectionIsValid: true)
  }
  @Test func completeOpenCountsRemainUnvotedAndZeroIsKnown() {
    let open = poll([7, 3])
    #expect(open.canPreviewResults && open.totalVotes == 10)
    #expect(open.selectedChoiceID == nil && open.countsAreFinal == false)
    let zero = poll([0, 0])
    #expect(zero.canPreviewResults && zero.totalVotes == 0)
  }
  @Test func partialNegativeOverflowAndFinalCountsNeverBecomeAPreview() {
    #expect(!poll([7, nil]).canPreviewResults)
    #expect(!poll([-1, 3]).canPreviewResults)
    #expect(!poll([Int.max, 1]).canPreviewResults)
    #expect(!poll([7, 3], selected: "choice0").canPreviewResults)
    #expect(!poll([7, 3], final: true).canPreviewResults)
    #expect(!poll([7, 3], final: nil).canPreviewResults)
    #expect(!poll([7]).canPreviewResults)
  }
  @Test func oldCacheWithoutValidatedSelectionStaysReadOnly() throws {
    let bytes = Data(
      #"{"id":"synthetic","choices":[{"id":"a","label":"A","votes":1},{"id":"b","label":"B","votes":2}],"countsAreFinal":false}"#
        .utf8)
    let cached = try JSONDecoder().decode(PostPoll.self, from: bytes)
    #expect(cached.totalVotes == 3 && !cached.canPreviewResults)
  }
}
