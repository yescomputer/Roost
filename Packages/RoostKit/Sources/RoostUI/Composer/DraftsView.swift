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

  /// Drafts: on-device drafts, threads, X drafts and scheduled posts, and post activity. Every
  /// draft is a `DraftRow`; a row is deleted by swiping it or from its context menu, and X drafts
  /// are selected for deleting together with the system's Edit.
  struct DraftsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openRoute) private var openRoute
    let list: DraftListModel
    let attachments: any AttachmentStoring
    /// The scene's bottom notices, where a deletion offers Undo; one notice shows at a time.
    var notices: NoticeHost? = nil
    var editorPresented = false
    var modal = true
    let open: (Draft) -> Void
    var openThread: ((ThreadDraft?) -> Void)? = nil
    var newPost: (() -> Void)? = nil
    /// Opens a posted post from a sheet, which has to slide away first; a page pushes it.
    var openPost: ((PostIdentity) -> Void)? = nil
    @State private var unsentPresentation = UnsentDraftPresentation()
    @State private var editMode = EditMode.inactive
    @State private var selection: Set<String> = []

    var body: some View {
      Group {
        if modal {
          NavigationStack {
            draftsList
              .interactiveDismissDisabled(list.committingDeletions)
              .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                  ModalCloseButton {
                    Task { if await list.commitDeletions(attachments: attachments) { dismiss() } }
                  }.accessibilityIdentifier("drafts-done")
                }
                ToolbarItem(placement: .primaryAction) { newMenu }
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
      ReadingList(selection: $selection) {
        // Sections keep one order. A kind without drafts says so only while nothing else is
        // here, so what there is is not spread between empty cards; a list that could not be
        // read says so instead of claiming there are no drafts.
        activitySection(
          "On-device drafts",
          activities: list.activities.filter {
            $0.publication == nil && $0.draft.unsent?.auxiliary != true
          }, empty: hasRows ? nil : "No on-device drafts yet")
        if let openThread, !hasRows || !list.openThreads.isEmpty {
          Section("Threads") {
            if list.openThreads.isEmpty && settled {
              InlineState(empty: Text("No threads yet"))
            }
            ForEach(list.openThreads) { threadRow($0, open: openThread) }
          }
        }
        if let unsent = list.unsent {
          UnsentDraftSections(
            model: unsent, attachments: attachments, editing: editMode.isEditing,
            hidesEmpty: hasRows, presentation: unsentPresentation
          ).disabled(unsent.busy)
        }
        let posted = openThread == nil ? [] : list.postedThreads
        let published = list.activities.filter {
          $0.publication != nil && $0.draft.unsent?.auxiliary != true
        }
        if !posted.isEmpty || !published.isEmpty {
          Section {
            activityRows(published)
            if let openThread { ForEach(posted) { threadRow($0, open: openThread) } }
          } header: {
            Text("Post activity")
          } footer: {
            if list.hasCompletedActivity {
              Text("Single posts are listed until Roost closes. They stay on your profile.")
            }
          }
        }
        if list.hasCompletedActivity {
          // Only this list forgets them, which it does by itself when Roost closes: not a
          // deletion, so not red.
          Button("Hide published posts") {
            Task { await list.clearCompletedActivity() }
          }
          // The list's own row style: one line's height, across the row.
          .buttonStyle(.automatic)
          .accessibilityIdentifier("draft-clear-published")
        }
        if list.unreadable > 0 {
          Text("Some drafts were saved by a newer version of Roost and are kept for it.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        if list.failed {
          InlineState(
            failure: Text("Drafts could not be read. They are still on this device."),
            retry: RetryAction(identifier: "drafts-retry") { Task { await list.load() } })
        }
        if list.deletionFailed {
          StatusRow(
            tone: .failure, Text("The draft couldn't be deleted. Reopen it and try again."))
        }
      }
      .groupedReadingColumn()
      .environment(\.editMode, $editMode)
      .buttonStyle(.borderless)
      .accessibilityIdentifier("local-drafts-list")
      .disabled(list.committingDeletions)
      .toolbar {
        if list.unsent?.xDrafts.isEmpty == false {
          ToolbarItem(placement: .topBarTrailing) {
            SecondaryEditButton().environment(\.editMode, $editMode)
              .accessibilityIdentifier("x-drafts-select")
          }
        }
        if editMode.isEditing, let unsent = list.unsent {
          ToolbarItem(placement: .bottomBar) {
            Button("Delete selected X drafts", role: .destructive) {
              unsentPresentation.deletion = UnsentDeletion(
                owner: unsent.owner, targets: unsent.xDrafts.filter { selection.contains($0.id) })
            }
            .disabled(selection.isEmpty || unsent.busy)
            .accessibilityIdentifier("x-drafts-delete-selected")
          }
        }
      }
      .onChange(of: list.unsent?.xDrafts.map(\.id)) {
        let ids = Set(list.unsent?.xDrafts.map(\.id) ?? [])
        selection.formIntersection(ids)
        if ids.isEmpty { editMode = .inactive }
      }
      .onChange(of: list.pendingDeletionCount) { previous, count in
        // Each new removal brings the Undo notice back, even after another notice replaced it.
        if count > previous { notices?.draftRemoval = DraftRemovalNotice(list: list) }
      }
      .onChange(of: list.canUndoDeletion) {
        if !list.canUndoDeletion, notices?.draftRemoval?.list === list {
          notices?.draftRemoval = nil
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
    /// Where a new post can start here, the menu is the timeline roots' New post: a tap writes
    /// a post and holding it offers the other kinds.
    @ViewBuilder private var newMenu: some View {
      if let newPost {
        ReadingMenu {
          otherNewItems
        } label: {
          Label("New post", systemImage: "square.and.pencil")
        } primaryAction: {
          newPost()
        }
        .menuIndicator(.hidden)
        .accessibilityIdentifier("drafts-new")
      } else {
        ReadingMenu {
          otherNewItems
        } label: {
          Label("Create", systemImage: "plus")
        }
        .accessibilityIdentifier("drafts-new")
      }
    }

    @ViewBuilder private var otherNewItems: some View {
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
    }
    /// Whether any kind of draft or record is listed.
    private var hasRows: Bool {
      !list.activities.isEmpty || !list.currentThreads.isEmpty
        || list.unsent.map {
          !$0.xDrafts.isEmpty || !$0.scheduled.isEmpty || !$0.localCopies.isEmpty
        } == true
    }
    private var openPosted: ((PostIdentity) -> Void)? {
      openPost ?? openRoute.map { opener in { opener.open(.post($0)) } }
    }
    /// Loaded and readable, so an empty section really is empty.
    private var settled: Bool { !list.loading && !list.failed }

    @ViewBuilder private func activitySection(
      _ title: LocalizedStringKey, activities: [DraftActivity], empty: LocalizedStringKey? = nil
    ) -> some View {
      if activities.isEmpty, let empty, settled {
        Section(title) { InlineState(empty: Text(empty)) }
      } else if !activities.isEmpty {
        Section(title) { activityRows(activities) }
      }
    }

    private func activityRows(_ activities: [DraftActivity]) -> some View {
      ForEach(activities) { activity in
        // One view per row keeps the list on SwiftUI's fast path; a bare condition did not.
        VStack(spacing: 0) {
          if activity.canOpen {
            Button {
              open(activity.draft)
            } label: {
              row(activity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("draft-open-" + activity.id.uuidString)
          } else if case .completed(let post)? = activity.publication?.phase,
            let openPosted
          {
            // Posted: the row opens the post, as a posted thread's row opens the thread.
            Button {
              openPosted(post)
            } label: {
              row(activity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("draft-open-post-" + activity.id.uuidString)
          } else {
            row(activity)
          }
        }
        // A deletion waits for Undo in the scene's notice, so it needs no confirmation.
        .deletable(activity.canDelete, id: activity.id) {
          list.stageDeletion(activity.draft)
        }
      }
    }

    private func threadRow(_ thread: ThreadDraft, open: @escaping (ThreadDraft?) -> Void)
      -> some View
    {
      Button {
        open(thread)
      } label: {
        DraftRow(thread: thread) {
          if let snapshot = list.threadPublication(for: thread.id) {
            ThreadPublicationSummary(snapshot: snapshot) {
              Task { await list.stopThread(thread.id) }
            }
            .font(ReadingStyle.metadata).foregroundStyle(.secondary)
            // Under the thread's text, as a post's status is.
            .labelStyle(.readingInline)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("draft-thread-" + thread.id.uuidString)
      .deletable(list.canDelete(thread), id: thread.id) { list.stageDeletion(thread) }
    }

    /// The post, then its status with the time it was saved: "✓ Posted · 5m".
    private func row(_ activity: DraftActivity) -> some View {
      DraftRow(draft: activity.draft, dated: activity.publication == nil) {
        if let snapshot = activity.publication {
          PublishProgressView(snapshot: snapshot, date: activity.draft.updatedAt) {
            Task { await list.cancelPublication(snapshot.id) }
          }
          // Under the post's text, the status's symbol stays beside it, not in the list's column.
          .labelStyle(.readingInline)
        }
      }
    }
  }

  extension View {
    /// A draft's one way to delete, the same on every row: a swipe and the context menu.
    fileprivate func deletable(
      _ allowed: Bool, id: UUID, delete: @escaping () -> Void
    ) -> some View {
      modifier(DraftDeletable(allowed: allowed, id: id, delete: delete))
    }
  }

  /// The row leaves the list as it is deleted, and the rows after it close up; the menu's
  /// delete moves the same way as a swipe's.
  private struct DraftDeletable: ViewModifier {
    let allowed: Bool
    let id: UUID
    let delete: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
      content
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
          if allowed {
            Button("Delete", role: .destructive, action: animatedDelete)
              .accessibilityIdentifier("draft-swipe-delete-" + id.uuidString)
          }
        }
        .readingContextMenu {
          if allowed {
            Button("Delete draft", systemImage: "trash", role: .destructive, action: animatedDelete)
              .accessibilityIdentifier("draft-delete-action-" + id.uuidString)
          }
        }
    }
    private func animatedDelete() {
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { delete() }
    }
  }
#endif
