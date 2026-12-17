import Foundation
public import Observation
import RoostDomain
public import RoostIdentity
import RoostPlatform
import SwiftUI

/// A confirmation refreshes only pages of this exact account session and community.
@MainActor @Observable public final class CommunityPostUpdates {
  public private(set) var revision: UInt64 = 0
  public private(set) var lastOwner: AccountRef?
  public private(set) var lastCommunity: String?
  private var owners: Set<AccountRef> = []
  private var versions: [AccountRef: [String: UInt64]] = [:]
  public init() {}
  public func confirm(_ community: String, owner: AccountRef) {
    guard owners.contains(owner) else { return }
    lastOwner = owner
    lastCommunity = community
    versions[owner, default: [:]][community, default: 0] &+= 1
    revision &+= 1
  }
  public func version(community: String, owner: AccountRef) -> UInt64 {
    versions[owner]?[community] ?? 0
  }
  public func retain(_ owners: Set<AccountRef>) {
    self.owners = owners
    versions = versions.filter { owners.contains($0.key) }
    if let lastOwner, !owners.contains(lastOwner) {
      self.lastOwner = nil
      lastCommunity = nil
    }
  }
}

struct CommunityComposeStatus: View {
  let model: ComposerModel
  var body: some View {
    if model.isCommunityDraft {
      VStack(alignment: .leading, spacing: 8) {
        if model.checkingCommunity || (model.communityContext == nil && !model.communityReadFailed)
        {
          StatusRow(working: Text("Checking community membership…"))
        } else if let context = model.communityContext, context.membershipIsConfirmed {
          if context.community.membershipStatus == .requestPending {
            Label("Pending approval", systemImage: "clock")
            Text("Approval is required before you can post. Your draft is kept.")
          } else if context.community.membershipStatus != .member {
            Text("Join this community before posting. Your draft is kept.")
          }
        } else {
          StatusRow(
            tone: .failure,
            Text("Community membership could not be checked. Your draft is kept."),
            retry: RetryAction(
              disabled: model.postState == .posting, identifier: "composer-community-retry"
            ) { Task { await model.refreshCommunity() } }
          )
        }
        DisclosureGroup {
          Text("This post is shared with the community and your followers. Anyone can reply.")
            .font(.footnote).foregroundStyle(.secondary)
          if let rules = model.communityContext?.community.rules, !rules.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
              ForEach(rules.enumerated(), id: \.offset) { index, rule in
                VStack(alignment: .leading, spacing: 4) {
                  Text(verbatim: "\(index + 1). \(rule.name)").font(.subheadline.bold())
                  if let detail = rule.description { Text(detail).font(.subheadline) }
                }
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        } label: {
          Text("Community details")
        }
        .disclosureGroupStyle(.row)
        .accessibilityIdentifier("composer-community-rules")
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("composer-community-status")
    }
  }
}

/// Uses the reviewed joined-directory first screen. Selecting does not join or apply.
struct CommunityDestinationPicker: View {
  let model: ComposerModel
  @Environment(\.dismiss) private var dismiss
  @State private var page = TimelinePageModel()
  @State private var selectionFailed = false
  private var communities: [CommunitySummary] {
    Self.candidates(
      from: page.rows.flatMap(\.children).compactMap {
        guard case .community(let community) = $0.content else { return nil }
        return community
      })
  }
  /// The reviewed account-owned joined slice omits role in real responses. Offering its
  /// target does not grant posting permission: a row without a joined status reads a fresh
  /// header before posting, and X refuses a create from a non-member.
  static func candidates(from values: [CommunitySummary]) -> [CommunitySummary] {
    var ids: Set<String> = []
    return values.filter { community in
      guard community.role == nil || community.membershipStatus == .member,
        CommunityDraftTarget(id: community.id, name: community.name, broadcast: true).isValid,
        ids.insert(community.id).inserted
      else { return false }
      return true
    }
  }
  private var refreshFailed: Bool {
    if case .failed = page.state?.loads[.refresh] { return true }
    return false
  }
  var body: some View {
    NavigationStack {
      ReadingList {
        Section {
          Button {
            choose(.newPost)
          } label: {
            HStack(spacing: ReadingStyle.columnSpacing) {
              EntityIcon(symbol: "globe", size: ReadingStyle.smallAvatar)
              Text("Everyone").foregroundStyle(Color.primary)
              Spacer()
              if model.target == .newPost {
                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
              }
            }
          }
          .accessibilityAddTraits(model.target == .newPost ? .isSelected : [])
          .accessibilityIdentifier("composer-destination-everyone")

        }
        Section("Joined communities") {
          Text(model.communityMediaHelp).font(.footnote).foregroundStyle(.secondary)
          if page.phase == .opening { InlineState(loading: Text("Reading communities…")) }
          ForEach(communities, id: \.id) { community in
            Button {
              choose(
                .community(
                  CommunityDraftTarget(id: community.id, name: community.name, broadcast: true)),
                joined: community)
            } label: {
              HStack(spacing: ReadingStyle.columnSpacing) {
                EntityIcon(symbol: "person.3", size: ReadingStyle.smallAvatar)
                Text(community.name).foregroundStyle(Color.primary)
                Spacer()
                if model.target.communityDestination?.id == community.id {
                  Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
                }
              }
            }
            .accessibilityAddTraits(
              model.target.communityDestination?.id == community.id ? .isSelected : []
            )
            .disabled(
              !model.mediaPolicy.permits(
                model.attachments,
                target: .community(
                  CommunityDraftTarget(id: community.id, name: community.name, broadcast: true)))
                || model.poll != nil || !model.canChangeDestination
            )
            .accessibilityIdentifier("composer-destination-community-" + community.id)
          }
          if page.phase != .opening && communities.isEmpty {
            InlineState(empty: Text("No joined communities are available in this directory."))
          }
          if page.phase == .failed || refreshFailed {
            InlineState(
              failure: Text("Communities could not be refreshed."),
              retry: RetryAction { page.reload() })
          }
        }
        if selectionFailed {
          StatusRow(
            tone: .failure, Text("The destination could not be changed. Your draft is kept."))
        }
      }
      .navigationTitle("Post destination")
      #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar { ToolbarItem(placement: .cancellationAction) { ModalCloseButton { dismiss() } } }
      .task {
        guard let reader = model.communityReader else { return }
        page.start(
          query: QueryIdentity(
            account: model.owner.id, timeline: .communities, owner: model.owner.id.userID),
          account: model.owner, reader: reader, exposureActive: false)
      }
      .onDisappear { page.stop() }
    }
  }
  private func choose(_ target: DraftTarget, joined: CommunitySummary? = nil) {
    Task {
      if await model.selectDestination(target, joined: joined) {
        dismiss()
      } else {
        selectionFailed = true
      }
    }
  }
}
