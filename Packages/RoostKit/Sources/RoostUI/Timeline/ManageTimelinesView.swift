#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI

  /// The directory and pinned set are account-bound reads. A cached directory can be browsed,
  /// but additions require both a complete fresh directory and a complete fresh pinned set.
  struct ManageTimelinesView: View {
    @Environment(\.readingDisplay.accent) private var readingAccent
    let owner: AccountRef
    let service: AccountService
    let reading: ReadingServices
    let collections: CollectionServices
    let pinnedPage: TimelinePageModel
    var openCustomSource: ((CustomTimelineSource) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.readingServices.preferences) private var preferences
    @State private var directory = TimelinePageModel()
    /// Counts pin changes X confirmed, for one haptic each.
    @State private var search = ""
    @State private var order: PinnedOrderDraft?
    @State private var requestedAt: ContinuousClock.Instant?
    @State private var sniffing = false
    @State private var renamingSource: CustomTimelineSource?
    @State private var renameDraft = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Pin changes the reader asked for that X has not answered yet: while one is under way,
    /// the rows move between the groups when X confirms it. A pinned set read from X changes
    /// in place.
    @State private var readerChanges = 0
    private var model: PinningModel { collections.pinning }
    private var customModel: CustomTimelinesModel { collections.customTimelines }
    private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .pinnable) }
    private var candidates: [PinnedTimelineItem] {
      guard directory.owns(query: query, account: owner) else { return [] }
      return PinnedTimelineItem.items(from: directory.rows)
    }
    private var currentOwner: Bool { model.owner == owner }
    private var pinned: [PinnedTimelineItem] { currentOwner ? model.items : [] }
    private var available: [PinnedTimelineItem] {
      let selected = Set(pinned.map(\.route))
      return candidates.filter { !selected.contains($0.route) && matches($0) }
    }
    private var directoryRead: TimelineReadReceipt? {
      guard directory.owns(query: query, account: owner), directory.phase == .ready else {
        return nil
      }
      if case .failed = directory.state?.loads[.refresh] { return nil }
      return directory.state?.lastRead
    }
    private var directoryCurrent: Bool {
      PinningModel.isCurrentDirectoryRead(directoryRead, requestedAt: requestedAt)
    }
    private var readFailed: Bool {
      if pinnedPage.phase == .failed || model.readFailure != nil { return true }
      if case .failed = pinnedPage.state?.loads[.refresh] { return true }
      return false
    }
    private var loadingDirectory: Bool {
      if directory.phase == .opening || directory.phase == .idle { return true }
      if case .loading = directory.state?.loads[.refresh] { return true }
      if directory.phase == .failed { return false }
      if case .failed = directory.state?.loads[.refresh] { return false }
      // Restoring a cached snapshot can become ready before its fresh request starts.
      guard let requestedAt, let receipt = directory.state?.lastRead,
        receipt.startedAt >= requestedAt
      else { return true }
      return false
    }

    var body: some View {
      // Candidates and their eligibility are worked out once per pass, not once per row.
      let availableItems = available
      let availableRoutes = Set(availableItems.map(\.route))
      NavigationStack {
        ReadingList {
          Section {
            ForEach(pinned.filter(matches)) { item in
              row(item, pinned: true, changeable: canChange(item, pinned: true, availableRoutes))
            }
            if pinned.isEmpty { InlineState(empty: Text("No pinned timelines yet.")) }
            if pinned.count > 1 {
              // Reordering is its own page: the order is a draft saved to X in one write and
              // checked against the latest order, while pins here change one at a time.
              Button {
                order = PinnedOrderDraft(owner: owner)
              } label: {
                HStack {
                  Text("Change order").foregroundStyle(Color.primary)
                  Spacer(minLength: ReadingStyle.columnSpacing)
                  Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
              }
              // A plain button's chevron is the neutral gray of every other row's, not the accent.
              .buttonStyle(.plain)
              .disabled(!currentOwner || model.busy || !model.current || !model.complete)
              .accessibilityIdentifier("manage-timelines-edit")
            }
          } header: {
            Text("Pinned timelines")
          }
          if !customModel.sources(owner: owner).isEmpty {
            customSourcesSection
          }
          directorySections(availableItems, routes: availableRoutes)
          if customModel.sources(owner: owner).isEmpty {
            customSourcesSection
          }
          Section {
            LocalRequestCooldownNotice(cooldown: directory.cooldown)
            if loadingDirectory {
              InlineState(loading: Text("Loading timelines…"))
            } else if directory.phase == .failed || !directoryCurrent {
              StatusRow(
                tone: .failure,
                Text("Timelines could not be loaded. Your pinned choices have been kept."),
                retry: RetryAction(disabled: directory.cooldown.waiting) {
                  requestedAt = .now
                  directory.reload()
                })
            } else if availableItems.isEmpty {
              InlineState(empty: Text("No more matching timelines."))
            }
          }
          Section {
            LocalRequestCooldownNotice(cooldown: model.cooldown)
            if !model.busy && !model.current {
              if readFailed {
                StatusRow(
                  tone: .failure,
                  Text("Couldn't read the latest pinned timelines. Your changes are kept here."),
                  retry: RetryAction(disabled: model.cooldown.waiting) { model.requestFresh() })
              } else {
                StatusRow(working: Text("Reading pinned timelines…"))
              }
            } else if !model.busy && !model.complete {
              StatusRow(
                tone: .unknown,
                Text(
                  "Some pinned timelines could not be read. Refresh before changing their order."),
                retry: RetryAction(disabled: model.cooldown.waiting) { model.requestFresh() })
            }
            if pinnedPage.cacheWriteFailed {
              StatusRow(
                tone: .unknown,
                Text("The latest order could not be saved on this device. It is still saved on X."))
            }
          } footer: {
            Text("Pinned content appears at the top of Home.")
          }
        }
        .animation(
          readerChanges > 0 ? ReadingStyle.motion(reduced: reduceMotion) : nil,
          value: pinned.map(\.id)
        )
        .savingStatus(model.busy)
        .searchable(text: $search, prompt: Text("Search timelines"))
        .navigationTitle("Timelines")
        .navigationBarTitleDisplayMode(.inline)
        // Adding a custom source is a row of its section; the bar keeps only Done.
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            ModalDoneButton { dismiss() }.disabled(model.busy)
              .accessibilityIdentifier("manage-timelines-done")
          }
        }
        .navigationDestination(
          isPresented: Binding(get: { order != nil }, set: { if !$0 { order = nil } })
        ) {
          if let order { PinnedOrderView(draft: order, model: model, page: pinnedPage) }
        }
        .sheet(isPresented: $sniffing) {
          TimelineSnifferSheet(owner: owner, service: service, model: customModel)
        }
        .alert(
          "Rename source",
          isPresented: Binding(
            get: { renamingSource != nil },
            set: { if !$0 { renamingSource = nil } }),
          presenting: renamingSource
        ) { source in
          TextField("Timeline title", text: $renameDraft)
          Button("Save") {
            let nextTitle = renameDraft
            renamingSource = nil
            Task { try? await customModel.rename(id: source.id, title: nextTitle, owner: owner) }
          }
          Button("Cancel", role: .cancel) { renamingSource = nil }
        }
        .interactiveDismissDisabled(model.busy || customModel.busy)
      }
      .task(id: owner) {
        requestedAt = .now
        directory.start(
          query: query, account: owner, reader: reading.reader,
          sceneActive: scenePhase == .active, path: reading.network.path)
        directory.reload()
      }
      .onChange(of: scenePhase) {
        directory.sceneActivity(scenePhase == .active, renderingID: directory.renderingID)
      }
      .onChange(of: reading.network.path) {
        directory.networkPath(reading.network.path, renderingID: directory.renderingID)
      }
      .onChange(of: model.owner) { if !currentOwner { dismiss() } }
      .onDisappear { directory.stop() }
    }

    private func matches(_ item: PinnedTimelineItem) -> Bool {
      search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || item.title.localizedStandardContains(search)
    }

    private func matchesCustom(_ source: CustomTimelineSource) -> Bool {
      search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || source.title.localizedStandardContains(search)
        || source.operationName.localizedStandardContains(search)
    }

    @ViewBuilder private var customSourcesSection: some View {
      let saved = customModel.sources(owner: owner).filter(matchesCustom)
      if customModel.available || !saved.isEmpty {
        Section {
          if customModel.available {
            Button {
              sniffing = true
            } label: {
              Label(
                "Add custom source",
                systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(customModel.busy)
            .accessibilityIdentifier("manage-timelines-sniff-row")
          }
          ForEach(saved) { source in
            customRow(source)
          }
        } header: {
          Text("Custom sources")
        } footer: {
          Text(
            "Open a timeline on X, and Roost can add it here as a feed of its own."
          )
        }
      }
    }

    private func customRow(_ source: CustomTimelineSource) -> some View {
      HStack(spacing: ReadingStyle.columnSpacing) {
        Button {
          openCustomSource?(source)
          dismiss()
        } label: {
          PinnedTimelineLabel(customSource: source.id) {
            VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
              Text(verbatim: source.title)
                .foregroundStyle(.primary)
              Text(verbatim: source.operationName)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("custom-source-open-" + source.id.uuidString)

        Button {
          togglePin(source)
        } label: {
          // The app's one pin pair, as in the menus and on list and community pages: what a tap
          // does, in the accent. Unpinning is not destructive, so it takes no warning colour.
          Image(systemName: source.pinnedToHome ? "pin.slash" : "pin")
            .font(.body)
            .foregroundStyle(readingAccent)
            .symbolSwap(source.pinnedToHome)
            .minimumTapTarget()
        }
        .buttonStyle(.borderless)
        .disabled(customModel.busy)
        .accessibilityLabel(
          source.pinnedToHome ? Text("Unpin from Home") : Text("Pin to Home")
        )
        .accessibilityIdentifier("custom-source-pin-" + source.id.uuidString)
      }
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        Button(role: .destructive) {
          Task { await customModel.delete(id: source.id, owner: owner) }
        } label: {
          Label("Delete", systemImage: "trash")
        }
        .accessibilityIdentifier("custom-source-delete-" + source.id.uuidString)

        Button {
          renameDraft = source.title
          renamingSource = source
        } label: {
          Label("Rename", systemImage: "pencil")
        }
        .tint(readingAccent)
        .accessibilityIdentifier("custom-source-rename-" + source.id.uuidString)
      }
      .readingContextMenu {
        Button {
          openCustomSource?(source)
          dismiss()
        } label: {
          Label("Open timeline", systemImage: "arrow.up.right.square")
        }
        Button {
          togglePin(source)
        } label: {
          Label(
            source.pinnedToHome ? "Unpin from Home" : "Pin to Home",
            systemImage: source.pinnedToHome ? "pin.slash" : "pin")
        }
        Button {
          renameDraft = source.title
          renamingSource = source
        } label: {
          Label("Rename", systemImage: "pencil")
        }
        Button(role: .destructive) {
          Task { await customModel.delete(id: source.id, owner: owner) }
        } label: {
          Label("Delete", systemImage: "trash")
        }
      }
      .accessibilityElement(children: .contain)
    }

    private func togglePin(_ source: CustomTimelineSource) {
      Task {
        let pinned = !source.pinnedToHome
        await customModel.setPinned(id: source.id, pinned: pinned, owner: owner)
      }
    }

    @ViewBuilder private func directorySections(
      _ available: [PinnedTimelineItem], routes: Set<AppRoute>
    ) -> some View {
      let topics = available.filter { if case .topic = $0.route { true } else { false } }
      let lists = available.filter { if case .list = $0.route { true } else { false } }
      let communities = available.filter { if case .community = $0.route { true } else { false } }
      if !lists.isEmpty {
        Section("Lists") { ForEach(lists) { candidate($0, routes: routes) } }
      }
      if !communities.isEmpty {
        Section("Communities") { ForEach(communities) { candidate($0, routes: routes) } }
      }
      if !topics.isEmpty {
        Section("Topics") { ForEach(topics) { candidate($0, routes: routes) } }
      }
    }

    private func candidate(_ item: PinnedTimelineItem, routes: Set<AppRoute>) -> some View {
      row(item, pinned: false, changeable: canChange(item, pinned: false, routes))
    }

    private func canChange(_ item: PinnedTimelineItem, pinned: Bool, _ available: Set<AppRoute>)
      -> Bool
    {
      guard let target = PinningModel.target(item.route), pinned || available.contains(item.route)
      else { return false }
      return model.canChangeInManager(
        target, pinned: pinned, owner: owner, directoryRead: directoryRead,
        requestedAt: requestedAt, listFollows: collections.listFollows)
    }

    /// Pinning writes to X at once, so the rows are not in edit mode; their add and remove
    /// marks still lead the row in the edit control's look, as the bottom bar editor's do.
    private func row(_ item: PinnedTimelineItem, pinned: Bool, changeable: Bool) -> some View {
      HStack(spacing: ReadingStyle.groupGap) {
        if let target = PinningModel.target(item.route) {
          Button {
            guard changeable else { return }
            ReadingHaptic.press.play(preferences)
            readerChanges += 1
            Task {
              if pinned {
                await model.unpin(target, owner: owner)
              } else {
                await model.pin(target, owner: owner, title: item.title)
              }
              // The confirmed set is drawn, with its move, before the next read stops moving.
              try? await Task.sleep(for: .milliseconds(300))
              readerChanges -= 1
            }
          } label: {
            // The mark keeps the line's height; its target reaches 44 pt around it.
            RowEditMark(adding: !pinned, enabled: changeable)
              .frame(minWidth: ReadingStyle.minimumTap / 2)
              .contentShape(Rectangle().inset(by: -ReadingStyle.cardInset))
          }
          .buttonStyle(.borderless)
          .accessibilityLabel(pinned ? Text("Unpin from Home") : Text("Pin to Home"))
          .accessibilityIdentifier((pinned ? "manage-unpin-" : "manage-pin-") + item.id)
          .disabled(!changeable)
        }
        PinnedTimelineLabel(item: item).frame(maxWidth: .infinity, alignment: .leading)
      }.accessibilityElement(children: .contain)
    }

  }
#endif
