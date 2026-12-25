import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import SwiftUI

extension DraftBatch {
  nonisolated func replyChoices(owner: AccountRef, target: DraftTarget) -> [Draft] {
    guard case .reply = target else { return [] }
    return drafts.filter {
      $0.owner == owner.id && $0.target == target && $0.threadID == nil && $0.unsent == nil
        && publicationSnapshot?.confirmedReplyIDs.contains($0.id) != true
    }.sorted {
      let lhs = requiresReview($0)
      let rhs = requiresReview($1)
      return lhs != rhs ? lhs : $0.updatedAt > $1.updatedAt
    }
  }
  nonisolated func requiresReview(_ draft: Draft) -> Bool {
    publicationSnapshot?.receiptDraftIDs.contains(draft.id) == true
  }
}

#if canImport(UIKit)
  struct ReplyReviewAlerts: ViewModifier {
    let model: ComposerModel
    @Binding var confirmingSent: Bool
    @Binding var confirmingNotSent: Bool
    let reviewedAttempt: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var reviewFailed = false
    @State private var finishingReview = false
    func body(content: Content) -> some View {
      content
        .disabled(finishingReview)
        .interactiveDismissDisabled(finishingReview)
        .alert("Finish checking this reply?", isPresented: $confirmingSent) {
          Button("Finish review") {
            guard let attempt = reviewedAttempt else { return }
            finishingReview = true
            Task {
              defer { finishingReview = false }
              if await model.finishReviewedReply(attempt: attempt) {
                dismiss()
              } else {
                reviewFailed = true
              }
            }
          }
          Button("Keep checking", role: .cancel) {}
        } message: {
          Text(
            "Only finish if you found your reply. The local draft will close. Later edits stay in Drafts. Nothing will be sent."
          )
        }
        .alert(
          "Couldn’t finish checking. Reopen the draft and try again.", isPresented: $reviewFailed
        ) {}
        .alert("Confirm this post was not sent?", isPresented: $confirmingNotSent) {
          Button("I checked: not sent") {
            let attempt = reviewedAttempt
            Task {
              guard let attempt, model.publication?.publicationAttempt == attempt,
                model.outcomeIsUnknown
              else { return }
              await model.acknowledgePostReview()
            }
          }.accessibilityIdentifier("composer-confirm-unsent-accept")
          Button("Keep checking", role: .cancel) {}
        } message: {
          Text(
            "Check your profile first. Sending again after a mistaken confirmation can create a duplicate."
          )
        }
    }
  }

  struct ReplyReviewPage: View {
    let parent: PostIdentity
    let account: AccountRef
    let reading: ReadingServices
    @Environment(\.dismiss) private var dismiss
    var body: some View {
      NavigationStack {
        ProfilePage(
          account: account, user: .id(UserIdentity(userID: account.id.userID)),
          reading: reading, reviewReplies: true
        )
        .navigationTitle("My replies")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Back to draft") { dismiss() }
          }
          ToolbarItem(placement: .primaryAction) {
            NavigationLink("Original post") {
              PostReadingPage(post: parent, account: account, reading: reading, media: nil)
            }
          }
        }
      }
      .environment(\.timelinePageVisible, true)
      .transformEnvironment(\.postActions) { $0.compose = nil }
    }
  }

  struct ReplyDraftChoice: View {
    let model: ComposerModel
    let choose: (Draft?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [Draft] = []
    @State private var pending: Set<UUID> = []
    @State private var failed = false
    @State private var loading = true
    @State private var ticket = UUID()
    @State private var selected: Draft?

    var body: some View {
      NavigationStack {
        List {
          if loading { ProgressView() }
          if failed {
            Text("Drafts could not be read. They are still on this device.")
            Button("Retry") {
              selected = nil
              ticket = UUID()
            }
          }
          ForEach(choices, id: \.id) { draft in
            Button {
              selected = draft
              ticket = UUID()
            } label: {
              VStack(alignment: .leading) {
                Group {
                  if pending.contains(draft.id) {
                    Text("Check last reply")
                  } else {
                    Text("Continue reply")
                  }
                }
                .foregroundStyle(Color.accentColor)
                DraftRow(draft: draft)
              }
            }.buttonStyle(.plain)
          }
          if !loading { Button("Write another reply") { choose(nil) } }
        }
        .disabled(loading)
        .navigationTitle("Reply drafts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { ModalCloseButton { dismiss() } } }
      }.task(id: ticket) {
        loading = true
        failed = false
        defer { if !Task.isCancelled { loading = false } }
        do {
          let batch = try await model.drafts.drafts(owner: model.owner)
          try await model.drafts.validateOwner(model.owner)
          try Task.checkCancellation()
          choices = batch.replyChoices(owner: model.owner, target: model.target)
          pending = Set(choices.filter { batch.requiresReview($0) }.map(\.id))
          if let selected {
            if let current = choices.first(where: {
              $0.id == selected.id && $0.revision == selected.revision
            }) {
              choose(current)
            } else {
              failed = true
            }
            self.selected = nil
          } else if choices.isEmpty {
            if batch.unreadable.isEmpty { choose(nil) } else { failed = true }
          }
        } catch { if !Task.isCancelled { failed = true } }
      }
    }
  }
#endif
