import Foundation
import Observation
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import SafariServices
import SwiftUI
import Testing
import UIKit

@testable import RoostComposition
@testable import RoostPersistence
@testable import RoostUI

#if DEBUG
  @testable import RoostSynthetic

  private actor ShellActionsTestSecrets: SecretStore {
    private var values: [SecretKey: Data] = [:]
    func read(_ key: SecretKey) -> Data? { values[key] }
    func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
      guard values[key] == expected else { throw SecretStoreError.changed }
      values[key] = value
    }
  }

  @MainActor private final class ShellActionsTestWebContexts: WebContextStore {
    var contexts: Set<UUID> = []
    func identifiers() -> [UUID] { Array(contexts) }
    func remove(_ contextID: UUID) { contexts.remove(contextID) }
  }

  @MainActor @Observable private final class AnchorTestBox {
    var handlers: ShellActions.Handlers
    init(_ handlers: ShellActions.Handlers) { self.handlers = handlers }
  }

  private struct AnchorTestHost: View {
    let actions: ShellActions
    let box: AnchorTestBox
    var body: some View {
      Color.clear
        .modifier(ShellActionsAnchor(actions: actions, handlers: box.handlers))
    }
  }

  private struct HostedRowLocalSheetCellHost: UIViewControllerRepresentable {
    let menuState: TimelinePostMenuState
    let post: PostRowModel
    let analytics: any PostAnalyticsReading

    func makeUIViewController(context: Context) -> Controller {
      Controller(menuState: menuState, post: post, analytics: analytics)
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {}

    @MainActor final class Controller: UIViewController, UICollectionViewDataSource {
      let collectionView: UICollectionView
      let menuState: TimelinePostMenuState
      let post: PostRowModel
      let analytics: any PostAnalyticsReading

      init(
        menuState: TimelinePostMenuState, post: PostRowModel, analytics: any PostAnalyticsReading
      ) {
        self.menuState = menuState
        self.post = post
        self.analytics = analytics
        let layout = UICollectionViewFlowLayout()
        layout.itemSize = CGSize(width: 390, height: 120)
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(nibName: nil, bundle: nil)
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) { fatalError() }

      override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "cell")
        collectionView.dataSource = self
        view.addSubview(collectionView)
      }

      func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int)
        -> Int
      { 1 }

      func collectionView(
        _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
      ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "cell", for: indexPath)
        let state = menuState
        let post = post
        let analytics = analytics
        cell.contentConfiguration = UIHostingConfiguration {
          RowLocalSheetProbe(menuState: state, post: post, analytics: analytics)
        }
        return cell
      }
    }

    private struct RowLocalSheetProbe: View {
      @Bindable var menuState: TimelinePostMenuState
      let post: PostRowModel
      let analytics: any PostAnalyticsReading
      var body: some View {
        Text("Row")
          .sheet(isPresented: $menuState.showsAnalytics) {
            if let id = post.id {
              PostAnalyticsView(
                post: id, createdAt: post.createdAt, owner: post.owner, source: analytics)
            }
          }
      }
    }
  }

  private struct StubAnalyticsReader: PostAnalyticsReading {
    func analytics(_ post: PostIdentity, createdAt: Date?, owner: AccountRef) async throws
      -> PostAnalytics
    {
      PostAnalytics(metrics: [
        PostAnalytics.Metric(name: "Impressions", value: 42)
      ])
    }
  }

  @Suite(.serialized) @MainActor struct ShellActionsPresentationAppTests {
    private func makePost(owner: AccountRef, id: String, authorID: String = "author-1")
      -> PostRowModel
    {
      PostRowModel(
        id: PostIdentity(postID: id),
        owner: owner,
        revision: 1,
        author: UserRowModel(
          id: UserIdentity(userID: authorID), name: "Author", username: "author", avatar: nil,
          bio: nil, followers: nil, following: nil, available: true),
        text: AttributedString("Sample post text"),
        createdAt: Date(),
        counts: [:],
        media: [],
        quote: nil,
        repostedBy: nil,
        article: nil,
        available: true)
    }

    private func findCollectionControllers(in root: UIViewController)
      -> [TimelineCollectionViewController]
    {
      var found: [TimelineCollectionViewController] = []
      if let controller = root as? TimelineCollectionViewController {
        found.append(controller)
      }
      for child in root.children {
        found.append(contentsOf: findCollectionControllers(in: child))
      }
      if let presented = root.presentedViewController {
        found.append(contentsOf: findCollectionControllers(in: presented))
      }
      return found
    }

    private func findPresentedViewController(from root: UIViewController) -> UIViewController? {
      if let presented = root.presentedViewController, !presented.isBeingDismissed {
        return findPresentedViewController(from: presented) ?? presented
      }
      for child in root.children {
        if let found = findPresentedViewController(from: child) { return found }
      }
      return nil
    }

    private func navigationTitles(in controller: UIViewController) -> [String] {
      var titles: [String] = []
      if let title = controller.navigationItem.title, !title.isEmpty { titles.append(title) }
      if let title = controller.title, !title.isEmpty { titles.append(title) }
      if let nav = controller as? UINavigationController {
        for vc in nav.viewControllers {
          titles.append(contentsOf: navigationTitles(in: vc))
        }
      }
      for child in controller.children {
        titles.append(contentsOf: navigationTitles(in: child))
      }
      return titles
    }

    private func containsTextView(withID id: String, in view: UIView) -> Bool {
      if let tv = view as? UITextView, tv.accessibilityIdentifier == id { return true }
      for sub in view.subviews where containsTextView(withID: id, in: sub) { return true }
      return false
    }

    private func containsAccessibilityIdentifier(_ id: String, in view: UIView) -> Bool {
      if view.accessibilityIdentifier == id { return true }
      if let elements = view.accessibilityElements {
        for element in elements where containsAccessibilityIdentifier(id, inElement: element) {
          return true
        }
      }
      for sub in view.subviews where containsAccessibilityIdentifier(id, in: sub) {
        return true
      }
      return false
    }

    private func containsAccessibilityIdentifier(_ id: String, inElement element: Any) -> Bool {
      if let identifiable = element as? any UIAccessibilityIdentification,
        identifiable.accessibilityIdentifier == id
      {
        return true
      }
      if let view = element as? UIView {
        return containsAccessibilityIdentifier(id, in: view)
      }
      if let object = element as? NSObject, let children = object.accessibilityElements {
        for child in children where containsAccessibilityIdentifier(id, inElement: child) {
          return true
        }
      }
      return false
    }

    private func dismissAllPresented(
      from root: UIViewController,
      awaitingUncovered controller: TimelineCollectionViewController? = nil
    ) async throws {
      while let presented = findPresentedViewController(from: root) {
        if let safari = presented as? SFSafariViewController {
          safari.delegate?.safariViewControllerDidFinish?(safari)
        } else {
          presented.dismiss(animated: false)
        }
        try await waitForNativeFrame(timeout: .seconds(5)) {
          self.findPresentedViewController(from: root) !== presented
        }
      }
      if let controller {
        try await waitForNativeFrame(timeout: .seconds(5)) {
          root.view.layoutIfNeeded()
          return controller.currentInput?.environment.timelineOverlayPresented == false
        }
      } else {
        try await nextNativeFrame()
      }
    }

    /// Guards the root cause of A & B: `ShellActionsAnchor` must bind `actions.handlers` when
    /// SwiftUI installs and updates it, forward all 10 openers, and release `Handlers` on teardown.
    @Test(.timeLimit(.minutes(1)))
    func shellActionsAnchorBindsAllOpenersUpdatesAndReleases() async throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.keyWindow

      let owner = AccountRef(id: AccountID(userID: "100101"), sessionGeneration: 1)
      let samplePost = makePost(owner: owner, id: "900001")
      let sampleUser = try #require(samplePost.author)
      let sampleURL = try #require(URL(string: "https://example.com/post"))
      let sampleVideo = try #require(
        DraftVideoSource(
          post: PostIdentity(postID: "900001"), author: sampleUser.id, username: "author"))
      let sampleMediaSave = MediaSavePresentation(
        owner: owner, media: [],
        batch: MediaSaveBatch(owner: owner, media: [], post: samplePost.id, appearance: nil))
      let sampleManage = PostManagementRequest(
        target: PostManagementTarget(owner: owner, post: PostIdentity(postID: "900001")),
        isRoot: true)
      let sampleHidden = HiddenReplyTarget(
        owner: owner, root: PostIdentity(postID: "900001"), reply: PostIdentity(postID: "900002"))
      let sampleReport = PostManagementTarget(owner: owner, post: PostIdentity(postID: "900001"))

      let actions = ShellActions()
      var firstHits: Set<String> = []
      var secondHits: Set<String> = []
      weak var weakFirst: ShellActions.Handlers?
      weak var weakSecond: ShellActions.Handlers?

      func runMountedChecks() async throws {
        var first: ShellActions.Handlers? = ShellActions.Handlers(
          compose: { _, _ in firstHits.insert("compose") },
          composeVideo: { _, _ in firstHits.insert("composeVideo") },
          exportPost: { _, _ in firstHits.insert("exportPost") },
          mediaSaved: { _ in firstHits.insert("mediaSaved") },
          manage: { _ in firstHits.insert("manage") },
          hiddenReplies: { _ in firstHits.insert("hiddenReplies") },
          report: { _ in firstHits.insert("report") },
          browse: { _ in firstHits.insert("browse") },
          listMembership: { _ in firstHits.insert("listMembership") },
          delete: { _ in
            firstHits.insert("delete")
            return true
          })
        weakFirst = first
        let firstID = try #require(first?.id)

        let box = AnchorTestBox(try #require(first))
        first = nil

        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: AnchorTestHost(actions: actions, box: box))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
          window.isHidden = true
          window.rootViewController = nil
          previous?.makeKey()
        }

        try await waitForNativeFrame { actions.handlers?.id == firstID }

        actions.composeOpener.open(
          .reply(PostIdentity(postID: "900001")), ComposeContext(author: nil, text: nil))
        actions.composeOpener.openWithVideo?(sampleVideo, ComposeContext(author: nil, text: nil))
        actions.exportOpener(samplePost)
        actions.mediaSaveFeedback.show(sampleMediaSave)
        actions.managementPresentation(pins: true, replies: true, disclosures: true).open(
          sampleManage)
        actions.hiddenReplyPresentation.open(sampleHidden)
        actions.reportPresentation.open(sampleReport)
        actions.browserOpener.open(sampleURL)
        actions.listMembershipPresentation.open(sampleUser)
        let deleted = await actions.deleteAction.perform(samplePost)

        #expect(deleted)
        #expect(
          firstHits == [
            "compose", "composeVideo", "exportPost", "mediaSaved", "manage",
            "hiddenReplies", "report", "browse", "listMembership", "delete",
          ])

        var second: ShellActions.Handlers? = ShellActions.Handlers(
          compose: { _, _ in secondHits.insert("compose") },
          exportPost: { _, _ in secondHits.insert("exportPost") })
        weakSecond = second
        let secondID = try #require(second?.id)
        box.handlers = try #require(second)
        second = nil

        try await waitForNativeFrame { actions.handlers?.id == secondID }
        try await waitForNativeFrame { weakFirst == nil }
        actions.composeOpener.open(
          .reply(PostIdentity(postID: "900001")), ComposeContext(author: nil, text: nil))
        actions.exportOpener(samplePost)
        #expect(secondHits == ["compose", "exportPost"])
      }

      try await runMountedChecks()
      try await waitForNativeFrame { weakSecond == nil && actions.handlers == nil }
      #expect(weakFirst == nil)
      #expect(weakSecond == nil)
      #expect(actions.handlers == nil)
    }

    /// Mounts a full `ReadingShell` in a window and verifies that actions retrieved from the live
    /// UIKit `TimelineCollectionViewController` hosted environment (both Home and Post Detail)
    /// present the expected sheets/banners and release `SceneNavigation` on teardown.
    @Test(.timeLimit(.minutes(2)))
    func readingShellHostedRowActionsPresentComposerExportAndSiblingSheets() async throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.keyWindow

      let persistence = try await PersistenceActor.open(inMemory: true)
      let base = URL.temporaryDirectory.appendingPathComponent("Roost-shell-actions-\(UUID())")
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: base) }

      let attachmentsDir = base.appendingPathComponent("attachments")
      let dataRoot = try ApplicationSupportRoot.temporaryForTesting(attachmentsDir)
      let attachmentStore = AttachmentStore(root: attachmentsDir, gated: true)
      let contexts = ShellActionsTestWebContexts()
      let service = AccountService(
        persistence: persistence, vault: CredentialVault(store: ShellActionsTestSecrets()),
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
        attachmentsRoot: base.appendingPathComponent("attachments"), reposts: true)
      let requests = try ReadingAssemblyRequests(service: service, configuration: configuration)
      await requests.synchronize(snapshot)
      let preferences = PreferencesModel(store: PreferenceStore(persistence: persistence))
      await preferences.loadDevice()
      preferences.set(.inAppBrowser, value: "on")
      await preferences.flush()
      let options = ReadingAssemblyOptions(
        attachmentsRoot: attachmentsDir, dataRoot: dataRoot, configuration: configuration,
        mediaSaveDirectory: base.appendingPathComponent("saves"),
        sharedAttachmentStore: attachmentStore)
      let environment = try ReadingEnvironment(
        persistence: persistence, service: service, root: base.appendingPathComponent("cache"),
        preferences: preferences, options: options, requestAssembly: requests)
      await environment.synchronize(snapshot)

      weak var discardedNavigation: SceneNavigation?
      weak var discardedHost: UIViewController?
      weak var discardedDetail: UIViewController?
      weak var discardedHandlers: ShellActions.Handlers?

      func exerciseShell() async throws {
        let navigation = SceneNavigation()
        discardedNavigation = navigation
        navigation.bind(owner)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        let host = UIHostingController(
          rootView: ReadingShell(
            account: owner, service: service, features: environment, navigation: navigation,
            synthetic: true, managingAccounts: .constant(false)
          )
          .environment(\.scenePhase, .active)
          .environment(\.locale, Locale(identifier: "en_US")))
        discardedHost = host
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
          window.isHidden = true
          window.rootViewController = nil
          previous?.makeKey()
        }

        var step = "home-controller"
        do {
          // 1. Wait for Home collection controller and extract its live hosted-cell environment.
          var homeController: TimelineCollectionViewController?
          try await waitForNativeFrame(timeout: .seconds(10)) {
            host.view.layoutIfNeeded()
            homeController = self.findCollectionControllers(in: host).first {
              $0.currentInput?.isDetailPage == false
                && $0.currentInput?.environment.postActions.compose != nil
                && $0.currentInput?.environment.postActions.exportPostImage != nil
            }
            return homeController != nil
          }
          let homeEnv = try #require(homeController?.currentInput?.environment)
          let homePost = makePost(owner: owner, id: "800001")

          // Home Reply -> Composer sheet
          step = "home-reply-present"
          let homeCompose = try #require(homeEnv.postActions.compose)
          homeCompose.open(
            .reply(PostIdentity(postID: "800001")), ComposeContext(author: "author", text: "Hello"))
          try await waitForNativeFrame(timeout: .seconds(5)) {
            guard let presented = self.findPresentedViewController(from: host) else { return false }
            presented.view.layoutIfNeeded()
            return self.containsTextView(withID: "composer-text", in: presented.view)
          }
          step = "home-reply-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: homeController)

          // Home Share as Image -> PostImageExportView sheet
          step = "home-export-present"
          let homeExport = try #require(homeEnv.postActions.exportPostImage)
          homeExport(homePost)
          try await waitForNativeFrame(timeout: .seconds(5)) {
            guard let presented = self.findPresentedViewController(from: host) else { return false }
            presented.view.layoutIfNeeded()
            let titles = self.navigationTitles(in: presented)
            return titles.contains("Share as Image")
              || titles.contains(String(localized: "Share as Image"))
              || self.containsAccessibilityIdentifier("post-image-close", in: presented.view)
          }
          step = "home-export-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: homeController)

          // 2. Push Post Detail (800005) and verify detail hosted-cell Reply, Quote, Export, and sibling sheets.
          step = "detail-controller"
          navigation.open(.route(.post(PostIdentity(postID: "800005"))))
          var detailController: TimelineCollectionViewController?
          try await waitForNativeFrame(timeout: .seconds(10)) {
            host.view.layoutIfNeeded()
            detailController = self.findCollectionControllers(in: host).first {
              $0.currentInput?.isDetailPage == true
                && $0.currentInput?.environment.postActions.compose != nil
                && $0.currentInput?.environment.postActions.exportPostImage != nil
            }
            return detailController != nil
          }
          let detailEnv = try #require(detailController?.currentInput?.environment)
          discardedDetail = detailController
          discardedHandlers = (detailEnv.postActions.actionsOwner as? ShellActions)?.handlers
          #expect(discardedHandlers != nil)
          let detailPost = makePost(owner: owner, id: "800005")

          // Detail focal post Reply -> Composer sheet (issue A)
          step = "detail-reply-present"
          let detailCompose = try #require(detailEnv.postActions.compose)
          detailCompose.open(
            .reply(PostIdentity(postID: "800005")), ComposeContext(author: "author", text: "Focal"))
          try await waitForNativeFrame(timeout: .seconds(5)) {
            guard let presented = self.findPresentedViewController(from: host) else { return false }
            presented.view.layoutIfNeeded()
            return self.containsTextView(withID: "composer-text", in: presented.view)
          }
          step = "detail-reply-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: detailController)

          // Detail focal post Share as Image with translation -> PostImageExportView sheet (issue B)
          step = "detail-export-present"
          let detailExport = try #require(detailEnv.postActions.exportPostImage)
          detailExport(detailPost, translation: PostImageTranslation(text: "Translated text"))
          try await waitForNativeFrame(timeout: .seconds(5)) {
            guard let presented = self.findPresentedViewController(from: host) else { return false }
            presented.view.layoutIfNeeded()
            let titles = self.navigationTitles(in: presented)
            return titles.contains("Share as Image")
              || titles.contains(String(localized: "Share as Image"))
              || self.containsAccessibilityIdentifier("post-image-close", in: presented.view)
          }
          step = "detail-export-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: detailController)

          // Detail Quote -> Composer sheet
          step = "detail-quote-present"
          detailCompose.open(
            .quote(PostIdentity(postID: "800005")), ComposeContext(author: "author", text: "Focal"))
          try await waitForNativeFrame(timeout: .seconds(5)) {
            guard let presented = self.findPresentedViewController(from: host) else { return false }
            presented.view.layoutIfNeeded()
            return self.containsTextView(withID: "composer-text", in: presented.view)
          }
          step = "detail-quote-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: detailController)

          // Sibling: Content disclosure / Post management sheet
          step = "management-present"
          let management = try #require(detailEnv.postActions.managementPresentation)
          management.open(
            PostManagementRequest(
              target: PostManagementTarget(owner: owner, post: PostIdentity(postID: "800005")),
              isRoot: true))
          try await waitForNativeFrame(timeout: .seconds(5)) {
            self.findPresentedViewController(from: host) != nil
          }
          step = "management-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: detailController)

          // Sibling: List membership sheet (via ReadingSocialScope)
          step = "list-membership-present"
          let listMembership = try #require(detailEnv.socialActions.listMembershipPresentation)
          let otherUser = UserRowModel(
            id: UserIdentity(userID: "200002"), name: "Other", username: "other", avatar: nil,
            bio: nil, followers: nil, following: nil, available: true)
          listMembership.open(otherUser)
          try await waitForNativeFrame(timeout: .seconds(5)) {
            self.findPresentedViewController(from: host) != nil
          }
          step = "list-membership-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: detailController)

          // Sibling: In-app browser (via BrowserOpener)
          step = "browser-present"
          let browser = try #require(detailEnv.postActions.browserOpener)
          browser.open(try #require(URL(string: "https://example.com")))
          try await waitForNativeFrame(timeout: .seconds(5)) {
            self.findPresentedViewController(from: host) is SFSafariViewController
          }
          step = "browser-dismiss"
          try await dismissAllPresented(from: host, awaitingUncovered: detailController)

          // Sibling: Media save feedback banner (via MediaSaveFeedback)
          step = "media-save"
          let mediaSaveFeedback = try #require(detailEnv.postActions.mediaSaveFeedback)
          let saveBatch = MediaSaveBatch(
            owner: owner, media: [], post: detailPost.id, appearance: nil)
          mediaSaveFeedback.show(MediaSavePresentation(owner: owner, media: [], batch: saveBatch))
          try await nextNativeFrame()

          // Sibling: Delete post action reaches shell deletion coordinator
          step = "delete-post"
          let deleteAction = try #require(detailEnv.postActions.deletePost)
          let ownPost = makePost(owner: owner, id: "800001", authorID: owner.id.userID)
          _ = await deleteAction.perform(ownPost)
        } catch {
          let presented = self.findPresentedViewController(from: host)
          let titles = presented.map { self.navigationTitles(in: $0) } ?? []
          Issue.record(
            "Step '\(step)' failed (\(error)): presented=\(String(describing: presented.map { type(of: $0) })) titles=\(titles)"
          )
          throw error
        }
      }

      try await exerciseShell()
      do {
        try await waitForNativeFrame {
          discardedHost == nil && discardedDetail == nil && discardedHandlers == nil
        }
      } catch {
        Issue.record(
          "Teardown retained shell state: hostAlive=\(discardedHost != nil) detailAlive=\(discardedDetail != nil) handlersAlive=\(discardedHandlers != nil) navAlive=\(discardedNavigation != nil)"
        )
        throw error
      }
      #expect(discardedHost == nil)
      #expect(discardedDetail == nil)
      #expect(discardedHandlers == nil)
    }

    /// Verifies that row-local `.sheet` presentations (such as `PostAnalyticsView`) inside a
    /// `UIHostingConfiguration` cell still present cleanly on iOS.
    @Test(.timeLimit(.minutes(1)))
    func hostedCellRowLocalPostAnalyticsSheetPresents() async throws {
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previous = scene.keyWindow

      let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
      let ownPost = makePost(owner: owner, id: "800099", authorID: owner.id.userID)
      let menuState = TimelinePostMenuState()

      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
      let host = UIHostingController(
        rootView: HostedRowLocalSheetCellHost(
          menuState: menuState, post: ownPost, analytics: StubAnalyticsReader()
        )
        .environment(\.locale, Locale(identifier: "en_US")))
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
      }

      try await nextNativeFrame()
      host.view.layoutIfNeeded()
      menuState.showsAnalytics = true

      do {
        try await waitForNativeFrame(timeout: .seconds(5)) {
          guard let presented = self.findPresentedViewController(from: host) else { return false }
          presented.view.layoutIfNeeded()
          let titles = self.navigationTitles(in: presented)
          return titles.contains {
            $0.localizedCaseInsensitiveCompare("Post Analytics") == .orderedSame
          }
            || titles.contains(String(localized: "Post analytics"))
            || self.containsAccessibilityIdentifier(
              "post-analytics-metric-Impressions", in: presented.view)
        }
      } catch {
        let presented = self.findPresentedViewController(from: host)
        let titles = presented.map { self.navigationTitles(in: $0) } ?? []
        Issue.record(
          "Analytics sheet failed (\(error)): presented=\(String(describing: presented.map { type(of: $0) })) titles=\(titles)"
        )
        throw error
      }
      try await dismissAllPresented(from: host)
    }
  }
#endif
