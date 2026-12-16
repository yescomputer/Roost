#if os(iOS) && DEBUG
  import Foundation
  import RoostApplication
  import RoostCredentials
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import RoostNetworking
  import RoostPlatform
  import RoostProtocol
  import SwiftUI
  import Testing
  import UIKit

  @testable import RoostComposition
  @testable import RoostPersistence
  @testable import RoostSynthetic
  @testable import RoostUI

  private actor ListMembersTestSecrets: SecretStore {
    private var values: [SecretKey: Data] = [:]
    func read(_ key: SecretKey) -> Data? { values[key] }
    func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
      guard values[key] == expected else { throw SecretStoreError.changed }
      values[key] = value
    }
  }

  @MainActor private final class ListMembersTestWebContexts: WebContextStore {
    var contexts: Set<UUID> = []
    func identifiers() -> [UUID] { Array(contexts) }
    func remove(_ contextID: UUID) { contexts.remove(contextID) }
  }

  @Suite(.serialized) @MainActor struct ListMembersAppTests {
    private func scrollViews(in view: UIView) -> [UIScrollView] {
      ((view as? UIScrollView).map { [$0] } ?? [])
        + view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func segmentedControls(in view: UIView) -> [UISegmentedControl] {
      ((view as? UISegmentedControl).map { [$0] } ?? [])
        + view.subviews.flatMap { segmentedControls(in: $0) }
    }

    private func buttons(withID id: String, in view: UIView) -> [UIControl] {
      let own: [UIControl] =
        if let control = view as? UIControl, control.accessibilityIdentifier == id {
          [control]
        } else {
          []
        }
      return own + view.subviews.flatMap { buttons(withID: id, in: $0) }
    }

    private func makeEnvironment(base: URL) async throws -> (ReadingEnvironment, AccountRef) {
      let persistence = try await PersistenceActor.open(inMemory: true)
      let attachmentsDir = base.appendingPathComponent("attachments")
      let dataRoot = try ApplicationSupportRoot.temporaryForTesting(attachmentsDir)
      let attachmentStore = AttachmentStore(root: attachmentsDir, gated: true)
      let contexts = ListMembersTestWebContexts()
      let service = AccountService(
        persistence: persistence, vault: CredentialVault(store: ListMembersTestSecrets()),
        pointer: ActiveAccountPointer.inMemory(), webContexts: contexts,
        ownsAllWebContexts: false, attachments: attachmentStore,
        durableReceipts: DurableAccountReceipts(root: dataRoot))
      try await service.start()
      let lease = try await service.beginLogin(target: nil)
      contexts.contexts.insert(lease.contextID)
      let candidate = try WebIdentity.candidate(
        cookies: [
          CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
          CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
          CookieRecord(name: "twid", value: "u%3D100001", domain: ".x.com"),
        ],
        profile: BrowserProfile(
          userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
        at: #require(URL(string: "https://x.com/home")))
      try await service.completeLogin(candidate, lease: lease)

      let snapshot = try #require(service.current)
      let owner = try #require(snapshot.accounts.first?.reference)
      let configuration = try DevelopmentReadingConfiguration.synthetic(
        service: service, root: base.appendingPathComponent("cache"),
        attachmentsRoot: attachmentsDir, reposts: true)
      let requests = try ReadingAssemblyRequests(service: service, configuration: configuration)
      await requests.synchronize(snapshot)
      let preferences = PreferencesModel(store: PreferenceStore(persistence: persistence))
      await preferences.loadDevice()
      let options = ReadingAssemblyOptions(
        attachmentsRoot: attachmentsDir, dataRoot: dataRoot, configuration: configuration,
        mediaSaveDirectory: base.appendingPathComponent("saves"),
        sharedAttachmentStore: attachmentStore)
      let environment = try ReadingEnvironment(
        persistence: persistence, service: service, root: base.appendingPathComponent("cache"),
        preferences: preferences, options: options, requestAssembly: requests)
      await environment.synchronize(snapshot)
      return (environment, owner)
    }

    @Test func addingMemberInFindShowsImmediatelyOnReturnToMembersWithRemoveControl() async throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.keyWindow
      let base = URL.temporaryDirectory.appendingPathComponent("Roost-list-members-\(UUID())")
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: base) }
      let (environment, owner) = try await makeEnvironment(base: base)

      let created = try #require(
        await environment.collections.listManagement.create(
          ListDetails(name: "Empty Private", description: "", isPrivate: true), owner: owner))

      let window = UIWindow(windowScene: scene)
      let host = UIHostingController(
        rootView: NavigationStack {
          ListMembersView(
            list: created.id, owner: owner, reading: environment.reading,
            collections: environment.collections)
        })
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
      }

      try await waitForNativeFrame {
        !self.segmentedControls(in: window).isEmpty && !self.scrollViews(in: window).isEmpty
      }
      #expect(buttons(withID: "list-member-remove", in: window).isEmpty)

      let seg = try #require(segmentedControls(in: window).first)
      // Switch to Find (index 2).
      seg.selectedSegmentIndex = 2
      seg.sendActions(for: .valueChanged)
      for _ in 0..<4 { try await nextNativeFrame() }

      // Confirm addition with a user row (as Find/Suggested supplies).
      let addedProfile = UserRowModel(
        id: UserIdentity(userID: "900002"), name: "Synthetic Author", username: "synthetic_author",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true)
      await environment.collections.listManagement.changeMember(
        true, user: addedProfile.id, list: created.id, owner: owner, profile: addedProfile)

      // Switch back to Members (index 0): row and Remove button appear immediately.
      seg.selectedSegmentIndex = 0
      seg.sendActions(for: .valueChanged)
      try await waitForNativeFrame {
        self.buttons(withID: "list-member-remove", in: window).count == 1
      }
      #expect(buttons(withID: "list-member-remove", in: window).count == 1)

      // Removing the member immediately clears the row.
      await environment.collections.listManagement.changeMember(
        false, user: addedProfile.id, list: created.id, owner: owner)
      try await waitForNativeFrame {
        self.buttons(withID: "list-member-remove", in: window).isEmpty
      }
    }

    @Test func emptyMembersDirectoryAlwaysBouncesAndPullToRefreshLoadsMembers() async throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.keyWindow
      let base = URL.temporaryDirectory.appendingPathComponent("Roost-list-refresh-\(UUID())")
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: base) }
      let (environment, owner) = try await makeEnvironment(base: base)

      let created = try #require(
        await environment.collections.listManagement.create(
          ListDetails(name: "Refresh Private", description: "", isPrivate: true), owner: owner))

      let window = UIWindow(windowScene: scene)
      let host = UIHostingController(
        rootView: NavigationStack {
          ListMembersView(
            list: created.id, owner: owner, reading: environment.reading,
            collections: environment.collections)
        })
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
      }

      try await waitForNativeFrame {
        guard let sv = self.scrollViews(in: window).first else { return false }
        return sv.refreshControl != nil && sv.alwaysBounceVertical
      }
      let sv = try #require(scrollViews(in: window).first)
      let rc = try #require(sv.refreshControl)
      #expect(sv.alwaysBounceVertical)
      #expect(buttons(withID: "list-member-remove", in: window).isEmpty)

      // Add a member out-of-band (without profile projection), then pull-to-refresh.
      await environment.collections.listManagement.changeMember(
        true, user: UserIdentity(userID: "900002"), list: created.id, owner: owner)
      rc.beginRefreshing()
      rc.sendActions(for: .valueChanged)
      try await waitForNativeFrame {
        self.buttons(withID: "list-member-remove", in: window).count == 1
      }
      #expect(buttons(withID: "list-member-remove", in: window).count == 1)
    }
  }
#endif
