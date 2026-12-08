#if canImport(UIKit)
  import CoreTransferable
  import Foundation
  import Observation
  import PhotosUI
  import RoostAppleBridges
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import RoostPlatform
  import RoostText
  import SwiftUI
  import UIKit
  import UniformTypeIdentifiers

  struct DraftsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.readingAccount.composerAccount) private var account
    @Environment(\.dynamicTypeSize) private var dynamicType
    let list: DraftListModel
    let attachments: any AttachmentStoring
    var editorPresented = false
    var modal = true
    let open: (Draft) -> Void
    var openThread: ((ThreadDraft?) -> Void)? = nil
    var newPost: (() -> Void)? = nil
    @State private var unsentPresentation = UnsentDraftPresentation()

    var body: some View {
      Group {
        if modal {
          NavigationStack {
            draftsList
              .interactiveDismissDisabled(list.committingDeletions)
              .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                  ModalDoneButton {
                    Task { if await list.commitDeletions(attachments: attachments) { dismiss() } }
                  }.accessibilityIdentifier("drafts-done")
                }
                ToolbarItem(placement: .topBarLeading) { newMenu }
              }
          }
        } else {
          draftsList
            .toolbar {
              ToolbarItem(placement: .primaryAction) { newMenu }
            }
        }
      }
      .modifier(
        UnsentDraftPresentationModifier(model: list.unsent, presentation: unsentPresentation)
      )
      .accessibilityIdentifier("drafts-list")
    }

    private var draftsList: some View {
      List {
        // Sections keep one order and say when they are empty; a list that could not be read
        // says so instead of claiming there are no drafts.
        activitySection(
          "On-device drafts",
          activities: list.activities.filter {
            $0.publication == nil && $0.draft.unsent?.auxiliary != true
          }, empty: "No on-device drafts yet")
        if let openThread {
          Section("Threads") {
            if list.currentThreads.isEmpty && settled {
              Text("No threads yet").foregroundStyle(.secondary)
            }
            ForEach(list.currentThreads) { thread in
              HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                  Button {
                    openThread(thread)
                  } label: {
                    VStack(alignment: .leading, spacing: 6) {
                      Text(
                        thread.items.first?.text.isEmpty == false
                          ? thread.items[0].text : String(localized: "Untitled thread")
                      )
                      .lineLimit(5).readingLineSpacing(thread.items.first?.text ?? "", size: 17)
                      .foregroundStyle(Color.primary)
                      // One quiet line: how much is posted, then when it was saved.
                      HStack(spacing: 4) {
                        if !thread.confirmed.isEmpty {
                          Text("\(thread.confirmed.count) of \(thread.items.count) posted")
                          Text(verbatim: "·").accessibilityHidden(true)
                        }
                        ReadingDate(date: thread.updatedAt)
                      }
                      .font(.caption).foregroundStyle(Color.secondary).lineLimit(1)
                    }.multilineTextAlignment(.leading)
                      .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                  }.buttonStyle(.plain)
                    .accessibilityIdentifier("draft-thread-" + thread.id.uuidString)
                  if let snapshot = list.threadPublications.first(where: { $0.id == thread.id }) {
                    ThreadPublicationSummary(snapshot: snapshot) {
                      Task { await list.stopThread(thread.id) }
                    }.foregroundStyle(.secondary)
                  }
                }
                if list.canDelete(thread) {
                  // The Undo bar takes a deletion back, so it needs no confirmation.
                  rowMenu(id: thread.id) { list.stageDeletion(thread) }
                }
              }
            }
          }
        }
        if let unsent = list.unsent {
          UnsentDraftSections(
            model: unsent, attachments: attachments, presentation: unsentPresentation
          ).disabled(unsent.busy)
        }
        activitySection(
          "Post activity",
          activities: list.activities.filter {
            $0.publication != nil && $0.draft.unsent?.auxiliary != true
          })
        if list.hasCompletedActivity {
          Button {
            Task { await list.clearCompletedActivity() }
          } label: {
            Text("Clear published records").fullWidthTapTarget()
          }
          .accessibilityIdentifier("draft-clear-published")
        }
        if list.unreadable > 0 {
          Text("Some drafts were saved by a newer version of Roost and are kept for it.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        if list.failed {
          Text("Drafts could not be read. They are still on this device.")
            .font(.footnote).foregroundStyle(.secondary)
          Button {
            Task { await list.load() }
          } label: {
            Text("Try again").fullWidthTapTarget()
          }
          .accessibilityIdentifier("drafts-retry")
        }
        if list.deletionFailed {
          Text("The draft couldn't be deleted. Reopen it and try again.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
      .buttonStyle(.borderless)
      .accessibilityIdentifier("local-drafts-list")
      .disabled(list.committingDeletions)
      .safeAreaInset(edge: .bottom) {
        if list.canUndoDeletion {
          // At accessibility sizes Undo goes under the message instead of squeezing it.
          let layout =
            dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout())
          layout {
            VStack(alignment: .leading, spacing: 4) {
              Text("Local draft removed")
              Text("You can undo until you close Drafts.").font(.caption).foregroundStyle(
                .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
              list.undoDeletion()
            } label: {
              Text("Undo").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.accessibilityIdentifier("draft-delete-undo")
          }.padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, 8).background(.bar)
        }
      }
      .navigationTitle("Drafts")
      .navigationBarTitleDisplayMode(.inline)
      .task { await list.load() }
      .task { await list.observePublications() }
      .task { await list.observeThreads() }
      .onDisappear {
        guard !editorPresented, unsentPresentation.editor == nil else { return }
        Task {
          _ = await list.commitDeletions(attachments: attachments)
          // The Drafts tab keeps its rows across tab switches; a closed sheet ends its list.
          if modal { list.stop() }
        }
      }
      // Undo lasts while the page is open; leaving the app keeps the deletion even if the
      // system ends Roost in the background.
      .onChange(of: scenePhase) { _, phase in
        guard phase == .background else { return }
        Task {
          let time = await ApplicationBackgroundHost().begin(named: "Delete drafts") {}
          _ = await list.commitDeletions(attachments: attachments)
          await time?.end()
        }
      }
    }

    /// Every way to start something new, in one place instead of rows inside the sections.
    private var newMenu: some View {
      Menu {
        if let newPost {
          Button("New post", systemImage: "square.and.pencil") { newPost() }
            .accessibilityIdentifier("drafts-new-post")
        }
        if let openThread {
          Button("New thread", systemImage: "bubble.left.and.bubble.right") { openThread(nil) }
            .accessibilityIdentifier("drafts-new-thread")
        }
        if let unsent = list.unsent {
          Button("New X draft", systemImage: "icloud.and.arrow.up") {
            unsentPresentation.editor = UnsentEditorSelection(owner: unsent.owner, kind: .draft)
          }
          .disabled(unsent.busy).accessibilityIdentifier("x-drafts-new")
          Button("New scheduled post", systemImage: "calendar.badge.clock") {
            unsentPresentation.editor = UnsentEditorSelection(
              owner: unsent.owner, kind: .scheduled)
          }
          .disabled(unsent.busy).accessibilityIdentifier("scheduled-posts-new")
        }
      } label: {
        Label("Create", systemImage: "plus").frame(minWidth: 44, minHeight: 44)
      }
      .accessibilityIdentifier("drafts-new")
    }
    /// Loaded and readable, so an empty section really is empty.
    private var settled: Bool { !list.loading && !list.failed }
    /// Local rows use the same "More" menu as X drafts and scheduled posts.
    private func rowMenu(id: UUID, delete: @escaping () -> Void) -> some View {
      Menu {
        Button("Delete draft", systemImage: "trash", role: .destructive, action: delete)
          .accessibilityIdentifier("draft-delete-action-" + id.uuidString)
      } label: {
        Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
          .frame(minWidth: 45, minHeight: 45).contentShape(Rectangle())
      }
      .accessibilityIdentifier("draft-actions-" + id.uuidString)
    }

    @ViewBuilder private func activitySection(
      _ title: LocalizedStringKey, activities: [DraftActivity], empty: LocalizedStringKey? = nil
    ) -> some View {
      if activities.isEmpty, let empty, settled {
        Section(title) { Text(empty).foregroundStyle(.secondary) }
      } else if !activities.isEmpty {
        Section(title) {
          ForEach(activities) { activity in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              VStack(alignment: .leading, spacing: 8) {
                if activity.canOpen {
                  Button {
                    open(activity.draft)
                  } label: {
                    draftSummary(activity.draft).frame(maxWidth: .infinity, alignment: .leading)
                      .contentShape(Rectangle())
                  }.buttonStyle(.plain)
                    .accessibilityIdentifier("draft-open-" + activity.id.uuidString)
                } else {
                  draftSummary(activity.draft)
                }
                if let snapshot = activity.publication {
                  PublishProgressView(snapshot: snapshot) {
                    Task { await list.cancelPublication(snapshot.id) }
                  }.font(.footnote).foregroundStyle(Color.secondary)
                }
              }
              if activity.canDelete {
                rowMenu(id: activity.id) { requestDeletion(activity.draft) }
              }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
              if activity.canDelete {
                Button("Delete", role: .destructive) { requestDeletion(activity.draft) }
                  .buttonStyle(.automatic)
                  .accessibilityIdentifier("draft-swipe-delete-" + activity.id.uuidString)
              }
            }
          }
        }
      }
    }
    /// The Undo bar takes a deletion back, so it needs no confirmation.
    private func requestDeletion(_ draft: Draft) { list.stageDeletion(draft) }

    private func draftSummary(_ draft: Draft) -> some View {
      VStack(alignment: .leading, spacing: 4) {
        DraftContentSummary(draft: draft)
        // What the draft answers and when it was saved share one quiet line.
        HStack(spacing: 4) {
          if case .reply = draft.target {
            Label("Reply", systemImage: "bubble.left")
            Text(verbatim: "·").accessibilityHidden(true)
          } else if case .quote = draft.target {
            Label("Quote", systemImage: "quote.bubble")
            Text(verbatim: "·").accessibilityHidden(true)
          }
          ReadingDate(date: draft.updatedAt)
        }.font(.caption).foregroundStyle(Color.secondary).lineLimit(1)
      }.multilineTextAlignment(.leading)
    }

  }
/// The creation choices that change the CreateTweet body. Only contexts with an observed shape
/// are enabled; a community post, a poll, a later thread item and mixed media keep the default.
/// They fold under one row so the post itself leads; the row names any choice already made,
/// and turning on scheduling is here too.
#endif
