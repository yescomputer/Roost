import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Reads a post's current poll for the page's account. It holds the reader and the account
/// rather than a closure, so the page's body passes hand polls an equal value.
nonisolated struct PollPostRefreshAction: Sendable, Equatable {
  let reader: TimelineReader
  let owner: AccountRef
  func callAsFunction(_ post: PostIdentity) async -> PostPoll? {
    try? await reader.pollState(post: post, owner: owner)
  }
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.reader === rhs.reader && lhs.owner == rhs.owner
  }
}

struct PostPollView: View {
  @Environment(\.readingDisplay.accent) private var readingAccent
  @Environment(\.readingDisplay.typography) private var typography
  private struct Deadline: Hashable {
    let date: Date?
    let active: Bool
  }
  let poll: PostPoll
  let destination: URL
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  let availableWidth: CGFloat
  var target: PollVoteTarget? = nil
  var author: UserIdentity? = nil
  @Environment(\.locale) private var locale
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.postActions.pollVoting) private var voting
  @Environment(\.postContext.pollPostRefresh) private var pollPostRefresh
  @Environment(\.displayScale) private var scale
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @State private var selection: String?
  @State private var previewResults = false
  /// Result bars stand at their length; they grow from the leading edge only after the
  /// reader's own vote is confirmed or they ask for the current results, once, so a poll that
  /// scrolls back into view (its hosted row rebuilt) does not replay them.
  @State private var barsShown = true
  /// The reader voted here and X has not answered yet.
  @State private var awaitingVote = false
  @Environment(\.postContext.rowState) private var rowState
  @Environment(\.postContext.hostedItemID) private var hostedItemID
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var now = Date()
  private var confirmed: String? {
    voting?.selection(in: poll, target: target) ?? poll.selectedChoiceID
  }
  private func canChoose(at now: Date) -> Bool {
    guard let voting, voting.available, let target, confirmed == nil,
      voting.state(target) == .ready
    else { return false }
    return PollProtocol.canVote(in: poll, author: author, owner: target.owner, now: now)
  }

  /// A vote X confirmed is shown, not felt; one it refused taps an error, and one whose result
  /// could not be learned a warning (`ReadingHaptic`). Only the reader's own vote taps.
  static func voteHaptic(from old: PollVotingModel.State?, to new: PollVotingModel.State?)
    -> ReadingHaptic?
  {
    guard old == .submitting else { return nil }
    switch new {
    case .ready, .unavailable: return .failure
    case .uncertain: return .unknown
    default: return nil
    }
  }

  nonisolated static func hasEnded(_ poll: PostPoll, now: Date) -> Bool {
    poll.countsAreFinal == true || poll.endsAt.map { $0 <= now } == true
  }

  nonisolated static func fraction(_ choice: PostPoll.Choice, in poll: PostPoll) -> Double? {
    guard let total = poll.totalVotes, total > 0, let votes = choice.votes,
      votes >= 0, votes <= total
    else { return nil }
    return Double(votes) / Double(total)
  }

  /// Revalidates cached card URLs and keeps the loader's account ownership distinct.
  nonisolated static func imageRequest(
    _ image: PostCard.Image, owner: AccountRef, preference: ImageQualityPreference,
    environment: MediaEnvironment, availableWidth: CGFloat, scale: CGFloat
  ) -> ImageRequest? {
    guard availableWidth.isFinite, scale.isFinite, availableWidth > 0, scale > 0,
      let resource = try? ImageVariantResolver.resolve(image.url)
    else { return nil }
    return ImageRequest(
      resource: resource, access: .account(owner), preference: preference,
      environment: environment,
      maximumDimension: ImageRequest.displayDimension(availableWidth * scale, limit: 2048))
  }

  var body: some View {
    pollContent(at: now)
      .task(id: Deadline(date: poll.endsAt, active: scenePhase == .active)) {
        now = Date()
        guard scenePhase == .active, let end = poll.endsAt else { return }
        // Sleep until the deadline. Recalculate on foreground and after clock adjustments.
        while end > now {
          do { try await Task.sleep(for: .seconds(end.timeIntervalSince(now))) } catch { return }
          guard !Task.isCancelled else { return }
          now = Date()
        }
      }
  }

  private func previewTitle(_ showingResults: Bool) -> LocalizedStringKey {
    showingResults ? "Back to choices" : "View current results"
  }

  private func previewToggle(showingResults: Bool) -> some View {
    Button {
      readerChangesLayout()
      if !previewResults { barsShown = false }
      previewResults.toggle()
    } label: {
      Text(previewTitle(showingResults)).minimumTapTarget(alignment: .trailing)
    }
    .font(typography.metadata).fixedSize().readingLinkTint()
    .accessibilityIdentifier("poll-preview-results")
  }

  private func pollContent(at now: Date) -> some View {
    let canChoose = canChoose(at: now)
    let showingResults = previewResults && canChoose && poll.canPreviewResults
    return
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        // The reader's own open poll says so before its choices, which read as results.
        if showsOwnPollNotice(at: now) {
          Text("You cannot vote in your own poll.")
            .font(typography.metadata).foregroundStyle(.secondary)
            .accessibilityIdentifier("poll-own")
        }
        ForEach(poll.choices) { choice in
          if canChoose && !showingResults {
            Button {
              selection = choice.id
            } label: {
              VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
                if let image = choice.image {
                  choiceImage(image, label: choice.label)
                    .accessibilityIdentifier("poll-choice-image-" + choice.id)
                }
                HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.columnSpacing) {
                  // The circle turns into the tick (`replace`) as the reader chooses.
                  Image(systemName: selection == choice.id ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(.tint)
                    .symbolSwap(selection)
                  Text(verbatim: choice.label).font(typography.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
              }
              .pollChoiceCard()
              .background(.quaternary.opacity(PollChoiceCard.fill), in: PollChoiceCard.shape)
              .contentShape(PollChoiceCard.shape)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("poll-select-" + choice.id)
          } else {
            choiceRow(choice)
          }
        }
        if showingResults {
          HStack(alignment: .center, spacing: ReadingStyle.columnSpacing) {
            Text("These counts are from the loaded post and are not final.")
              .font(typography.metadata).foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
            previewToggle(showingResults: true)
          }
        } else {
          votingStatus(at: now)
        }
        // One quiet line under the choices; it wraps only when it does not fit.
        HStack(alignment: .center, spacing: ReadingStyle.columnSpacing) {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: ReadingStyle.inlineGap) {
              footerFacts(separated: true, at: now)
            }.fixedSize()
            VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
              footerFacts(separated: false, at: now)
            }
          }
          .font(typography.metadata).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          // The link's target hangs above and below the footer, which keeps its text's height.
          Link(destination: destination) {
            Text("View poll on X").overhangingTarget(alignment: .trailing)
          }
          .font(typography.metadata).readingLinkTint()
          .pointerHighlight().accessibilityIdentifier("poll-open-web")
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading).readingCard()
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("post-poll")
      .readingHaptic(trigger: target.flatMap { voting?.state($0) }) { old, new in
        Self.voteHaptic(from: old, to: new)
      }
      .task(id: target) {
        if let target { await voting?.load(target) }
      }
      .onChange(of: confirmed) { old, new in
        // The reader's vote X confirmed: the choices become results, and the row grows as it
        // does for "Show more".
        guard awaitingVote, old == nil, new != nil else { return }
        awaitingVote = false
        readerChangesLayout()
      }
      .onChange(of: target) {
        selection = nil
        previewResults = false
        awaitingVote = false
      }
      .onChange(of: poll.choices.map(\.id)) {
        selection = nil
        previewResults = false
      }
  }

  /// In a timeline, the row's height change after the reader's own action moves the rows below
  /// with motion, as for "Show more" (`TimelineRowStateStore.readerChangedContent`).
  private func readerChangesLayout() {
    if let renderingID = hostedItemID?.renderingIdentity {
      rowState?.readerChangedContent(of: renderingID)
    }
  }

  private func showsOwnPollNotice(at now: Date) -> Bool {
    author?.userID == owner.id.userID && !Self.hasEnded(poll, now: now) && confirmed == nil
      && !canChoose(at: now)
  }

  @ViewBuilder private func votingStatus(at now: Date) -> some View {
    let ended = Self.hasEnded(poll, now: now)
    // The footer says the poll ended; only counts X has not confirmed need a word more.
    if ended, poll.countsAreFinal != true {
      Text("The loaded counts have not been confirmed as final.")
        .font(typography.metadata).foregroundStyle(.secondary)
        .accessibilityIdentifier("poll-final-unconfirmed")
    }
    if confirmed != nil {
      StatusRow(tone: .success, Text("You voted")).accessibilityIdentifier("poll-voted")
    } else if let target, let voting, voting.state(target) == .submitting {
      StatusRow(working: Text("Submitting vote…")).accessibilityIdentifier("poll-submitting")
    } else if let target, let voting, voting.state(target) == .uncertain {
      let checking = voting.isChecking(target)
      StatusRow(
        tone: .unknown,
        Text("Your vote could not be confirmed. Refresh the post to check the result."),
        retry: checking
          ? nil
          : pollPostRefresh.map { refresh in
            RetryAction(title: "Check result", identifier: "poll-check-result") {
              voting.checkResult(target) { await refresh(target.post) }
            }
          }
      )
      .accessibilityIdentifier("poll-vote-uncertain")
      if checking {
        StatusRow(working: Text("Checking result…"))
          .accessibilityIdentifier("poll-checking-result")
      }
    } else if !ended {
      if let target, let voting, voting.isUnsent(target) {
        StatusRow(tone: .failure, Text("Your vote was not sent. Try again."))
          .accessibilityIdentifier("poll-vote-unsent")
      }
      if let target, let voting, canChoose(at: now) {
        // Peeking at the results sits beside the vote, not on a line of its own.
        HStack(alignment: .center, spacing: ReadingStyle.columnSpacing) {
          Button("Vote") {
            if let selection {
              // The results that replace the choices once X confirms grow their bars.
              awaitingVote = true
              barsShown = false
              voting.submit(selection, poll: poll, target: target, author: author)
            }
          }
          .primaryConfirmation().disabled(selection == nil)
          .accessibilityIdentifier("poll-submit")
          Spacer(minLength: 0)
          if poll.canPreviewResults { previewToggle(showingResults: false) }
        }
      } else if author?.userID == owner.id.userID {
        // Said above the choices.
      } else if let target, let voting, voting.available, voting.state(target) == nil,
        PollProtocol.canVote(in: poll, author: author, owner: target.owner, now: now)
      {
        // The device's own vote record is read in a moment; the button waits for it.
        Button("Vote") {}
          .primaryConfirmation().disabled(true)
          .accessibilityIdentifier("poll-submit")
      } else {
        StatusRow(tone: .failure, Text("Voting is unavailable for this poll."))
          .accessibilityIdentifier("poll-vote-unavailable")
      }
    }
  }

  /// What the footer says after the total: when an open poll closes, or that it has closed.
  nonisolated enum FooterState: Equatable {
    case deadline(Date)
    case finalResults
    case ended
    case none
  }

  nonisolated static func footerState(_ poll: PostPoll, now: Date) -> FooterState {
    if hasEnded(poll, now: now) {
      return poll.countsAreFinal == true ? .finalResults : .ended
    }
    return poll.endsAt.map(FooterState.deadline) ?? .none
  }

  @ViewBuilder private func footerFacts(separated: Bool, at now: Date) -> some View {
    let separator = Text(verbatim: "·").accessibilityHidden(true)
    if let total = poll.totalVotes {
      Text("Total votes: \(total)").monospacedDigit()
        .accessibilityIdentifier("poll-total")
    } else {
      Text("Total votes unavailable")
        .accessibilityIdentifier("poll-counts-unknown")
    }
    switch Self.footerState(poll, now: now) {
    case .deadline(let date):
      if separated { separator }
      HStack(spacing: ReadingStyle.inlineGap) {
        Text("Deadline")
        ReadingDate(date: date, exact: true, includesTime: true)
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("poll-deadline")
    case .finalResults:
      if separated { separator }
      Text("Final results").accessibilityIdentifier("poll-final")
    case .ended:
      if separated { separator }
      Text("Poll ended").accessibilityIdentifier("poll-ended")
    case .none:
      EmptyView()
    }
  }

  /// Choices with the most votes, when the counts name a leader.
  nonisolated static func leaders(in poll: PostPoll) -> Set<String> {
    let votes = poll.choices.compactMap { choice in choice.votes.map { (choice.id, $0) } }
    guard let top = votes.map(\.1).max(), top > 0 else { return [] }
    return Set(votes.filter { $0.1 == top }.map(\.0))
  }

  /// One line per choice: its label, a mark for the account's vote and its share on the right
  /// in a fixed-width slot. The bar under it is the choice's true share of all votes.
  private func choiceRow(_ choice: PostPoll.Choice) -> some View {
    let fraction = Self.fraction(choice, in: poll)
    let leading = Self.leaders(in: poll).contains(choice.id)
    let percent = FloatingPointFormatStyle<Double>.Percent.percent.precision(
      .fractionLength(0)
    ).locale(locale)
    return VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      if let image = choice.image {
        choiceImage(image, label: choice.label)
          .accessibilityIdentifier("poll-choice-image-" + choice.id)
      }
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.columnSpacing) {
        Text(verbatim: choice.label).font(typography.body).fontWeight(
          leading ? .semibold : .regular
        )
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        if confirmed == choice.id {
          // The same mark and colour as the "You voted" status under the choices.
          Image(systemName: NoticeTone.success.symbol).foregroundStyle(NoticeTone.success.color)
            .accessibilityLabel(Text("You voted"))
        }
        if let fraction {
          ZStack(alignment: .trailing) {
            Text(1.0, format: percent).hidden()
            Text(fraction, format: percent)
              .contentTransition(.numericText(value: fraction))
          }
          .font(typography.metadata.monospacedDigit()).fontWeight(leading ? .semibold : .regular)
          .accessibilityLabel(Text("\(fraction, format: percent), votes: \(choice.votes ?? 0)"))
        } else if let votes = choice.votes, votes >= 0 {
          Text("Votes: \(votes)").font(typography.metadata).foregroundStyle(.secondary)
        }
      }
    }
    .pollChoiceCard()
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      GeometryReader { geometry in
        ZStack(alignment: .leading) {
          Rectangle().fill(.quaternary.opacity(PollChoiceCard.fill))
          if let fraction {
            Rectangle().fill(
              readingAccent.opacity(leading ? PollChoiceCard.leaderBar : PollChoiceCard.bar)
            )
            // A bar grows from the leading edge; under Reduce Motion it fades in at its length.
            .frame(width: geometry.size.width * (barsShown || reduceMotion ? fraction : 0))
            .opacity(barsShown || !reduceMotion ? 1 : 0)
          }
        }.clipShape(PollChoiceCard.shape)
      }
    }
    .onAppear {
      guard !barsShown else { return }
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { barsShown = true }
    }
    .animation(ReadingStyle.motion(reduced: reduceMotion), value: fraction)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("poll-choice-" + choice.id)
  }

  @ViewBuilder private func choiceImage(_ image: PostCard.Image, label: String) -> some View {
    if let request = Self.imageRequest(
      image, owner: owner, preference: imageQuality, environment: environment,
      availableWidth: availableWidth, scale: scale)
    {
      let size = choiceImageSize(image)
      RemoteImage(
        request: request,
        loader: images, contentMode: .fill
      )
      .frame(width: size.width, height: size.height)
      .clipShape(PollChoiceCard.imageShape)
      .hairline(in: PollChoiceCard.imageShape)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func choiceImageSize(_ image: PostCard.Image) -> CGSize {
    // The poll card's and the choice's padding on both sides.
    let width = max(
      1, availableWidth - 2 * (ReadingStyle.cardInset + PollChoiceCard.padding))
    let aspect: CGFloat
    if let sourceWidth = image.width, let sourceHeight = image.height,
      sourceWidth > 0, sourceHeight > 0
    {
      aspect = CGFloat(sourceWidth) / CGFloat(sourceHeight)
    } else {
      aspect = 1
    }
    return PollChoiceCard.imageSize(width: width, aspect: aspect)
  }
}

/// A choice is one card before and after voting: the same padding, height, fill and corner, so
/// the rows stay put when results replace the choices. Inside the poll's card, its corner is
/// concentric with the card's.
nonisolated enum PollChoiceCard {
  static let padding: CGFloat = 10
  static let fill: Double = 0.4
  static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: ReadingStyle.concentric()) }
  /// A choice's picture, inside the choice's own corner.
  static var imageShape: RoundedRectangle {
    RoundedRectangle(
      cornerRadius: ReadingStyle.concentric(in: ReadingStyle.concentric(), inset: padding))
  }
  static let imageMinimumHeight: CGFloat = 100
  static let imageMaximumHeight: CGFloat = 260
  /// A choice's picture at this width and width-over-height: its own shape, within the bounds,
  /// in the poll editor and the posted poll alike.
  static func imageHeight(width: CGFloat, aspect: CGFloat) -> CGFloat {
    min(imageMaximumHeight, max(imageMinimumHeight, width / max(0.25, aspect)))
  }
  /// How much of a picture's height may be cropped so that it fills the choice's width.
  static let imageCrop: CGFloat = 0.25
  /// The picture's frame, never with empty bars inside it: the whole width while that crops
  /// little (a square one), otherwise as wide as its height lets its shape be (a tall one).
  static func imageSize(width: CGFloat, aspect: CGFloat) -> CGSize {
    let height = imageHeight(width: width, aspect: aspect)
    let natural = width / max(0.25, aspect)
    guard natural * (1 - imageCrop) > height else { return CGSize(width: width, height: height) }
    return CGSize(width: min(width, height * max(0.25, aspect)), height: height)
  }
  /// The accent behind a choice's share of the votes; the leading choice reads stronger.
  static let bar: Double = 0.14
  static let leaderBar: Double = 0.28
}

extension View {
  fileprivate func pollChoiceCard() -> some View {
    padding(PollChoiceCard.padding).frame(minHeight: ReadingStyle.minimumTap)
  }
}
