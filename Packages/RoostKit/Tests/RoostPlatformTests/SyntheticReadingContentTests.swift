@testable import RoostSynthetic

#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostProtocol
  import RoostText
  import Synchronization
  import Testing

  @testable import RoostPlatform

  struct SyntheticReadingContentTests {
    @Test(arguments: [false, true], ["100001", "100002"])
    func createdPostsReadTheirExactOwnedBodyFromTheColdLedger(mixed: Bool, accountID: String)
      async throws
    {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let ledger = try SyntheticThreadPosts(root: root)
      let owner = AccountRef(id: AccountID(userID: accountID), sessionGeneration: 1)
      let publisher = SyntheticPostPublisher(writes: SyntheticWrites(), threads: ledger)
      let text = "The published body, kept across an ordinary cold read."
      let post: PostIdentity
      if mixed {
        post = try await publisher.createPhotoVideo(
          text: text,
          media: [
            PostMediaEvidence(id: "synthetic-media-video", kind: .video),
            PostMediaEvidence(
              id: "synthetic-media-photo", kind: .photo, altText: "A blue photograph."),
          ], owner: owner)
      } else {
        post = try await publisher.create(text: text, target: .newPost, mediaIDs: [], owner: owner)
      }
      let restored = try SyntheticThreadPosts(root: root)
      let query = QueryIdentity(account: owner.id, timeline: .post, owner: post.postID)
      let page = try #require(await restored.postPage(query: query))
      let batch = try await page.shape.normalize(
        page.payload, profile: SyntheticTimelines.profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: "cold-created-post"))
      let patch = try #require(batch.entities.posts.first { $0.id == post })
      guard case .value(.plain(let body)) = patch.content else {
        Issue.record("Created post lost its exact readable body")
        return
      }
      #expect(body.rawText == text)
      // The detail shows when the post was published, as a real create response does.
      guard case .value(let created) = patch.createdAt else {
        Issue.record("Created post lost its publication time")
        return
      }
      #expect(abs(created.timeIntervalSinceNow) < 600)
      let author = try #require(batch.entities.users.first { $0.id.userID == accountID })
      if accountID == "100001" {
        #expect(author.name == .value("Synthetic Account"))
        #expect(author.username == .value("roost_account"))
      } else {
        #expect(author.name == .value("Synthetic Account Two"))
        #expect(author.username == .value("roost_account_two"))
      }
      #expect(
        await restored.postPage(
          query: QueryIdentity(
            account: AccountID(userID: accountID == "100001" ? "100002" : "100001"),
            timeline: .post, owner: post.postID)) == nil)
    }

    @Test(arguments: [false, true])
    func creationObserverRunsOnlyAfterAnAcknowledgement(lost: Bool) async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let observed = Mutex<[PostIdentity]>([])
      let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
      let publisher = SyntheticPostPublisher(
        writes: SyntheticWrites(), threads: try SyntheticThreadPosts(root: root),
        createMode: lost ? .loseAcknowledgement : .success,
        onCreated: { post, captured in
          #expect(captured == owner)
          observed.withLock { $0.append(post) }
        })
      if lost {
        await #expect(throws: URLError.self) {
          try await publisher.create(
            text: "SYNTHETIC body", target: .newPost, mediaIDs: [],
            owner: owner, options: .default, onDispatched: nil)
        }
        #expect(observed.withLock { $0.isEmpty })
      } else {
        let post = try await publisher.create(
          text: "SYNTHETIC body", target: .newPost, mediaIDs: [],
          owner: owner, options: .default, onDispatched: nil)
        #expect(observed.withLock { $0 } == [post])
      }
    }

    @Test func editHistoryDatesFollowTheVersionOrder() async throws {
      let query = QueryIdentity(
        account: AccountID(userID: "100001"), timeline: .editHistory, owner: "800001")
      let page = try #require(SyntheticTimelines.page(for: query, direction: .refresh))
      let batch = try await page.shape.normalize(
        page.payload, profile: SyntheticTimelines.profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: "SYNTHETIC-history"))
      let older = try #require(batch.entities.posts.first { $0.id.postID == "799999" })
      let latest = try #require(batch.entities.posts.first { $0.id.postID == "800001" })
      #expect(older.createdAt == .value(Date(timeIntervalSince1970: 1_759_996_400)))
      #expect(latest.createdAt == .value(Date(timeIntervalSince1970: 1_759_998_200)))
    }

    @Test(arguments: ["800060", "800061"])
    func readingFixtureSurvivesTheActualSinglePostEnvelope(_ id: String) async throws {
      let query = QueryIdentity(account: AccountID(userID: "100001"), timeline: .post, owner: id)
      let page = try #require(SyntheticTimelines.page(for: query, direction: .refresh))
      let context = NormalizationContext(
        query: query, direction: .refresh, responseRevision: "synthetic-reading",
        fetchedAt: Date(timeIntervalSince1970: 100))
      let batch = try await page.shape.normalize(
        page.payload, profile: SyntheticTimelines.profile, context: context)
      let post = try #require(batch.entities.posts.first { $0.id.postID == id })
      guard case .value(let article) = post.articlePreview else {
        Issue.record("The reading fixture lost its article at the response boundary")
        return
      }
      #expect(article.title == "Synthetic public article")
      if id == "800060" {
        #expect(article.readingStatus == .full)
        #expect(article.body?.blocks.count == 3)
        #expect(article.body?.blocks[1].text.rawText.hasSuffix("ARTICLE_END") == true)
        guard case .value(.provided(let note)) = post.communityNote else {
          Issue.record("The reading fixture lost its community context")
          return
        }
        #expect(note.text == "Synthetic context source")
        #expect(note.sources.first?.url.host == "example.invalid")
      } else {
        #expect(article.readingStatus == .summary)
        #expect(article.body == nil)
      }
    }

    @Test func syntheticFollowUserActionAndVoteStayIsolatedPerViewerAccount() {
      let first = AccountID(userID: "100001")
      let second = AccountID(userID: "100002")
      let target = UserIdentity(userID: "900050")
      let writes = SyntheticWrites()
      writes.follow(true, user: target, account: first)
      writes.changeUser(.mute, user: target, account: first)
      writes.vote(PollChoiceID("choice1"), post: PostIdentity(postID: "800050"), account: first)

      let userPayload: JSONValue = .object([
        "__typename": .string("User"),
        "rest_id": .string(target.userID),
        "relationship_perspectives": .object(["following": .bool(false), "muting": .bool(false)]),
      ])
      let firstUser = writes.apply(to: userPayload, account: first)
      let secondUser = writes.apply(to: userPayload, account: second)
      #expect(firstUser.at(["relationship_perspectives", "following"]) == .bool(true))
      #expect(firstUser.at(["relationship_perspectives", "muting"]) == .bool(true))
      #expect(secondUser.at(["relationship_perspectives", "following"]) == .bool(false))
      #expect(secondUser.at(["relationship_perspectives", "muting"]) == .bool(false))

      let pollPayload: JSONValue = .object([
        "__typename": .string("Tweet"),
        "rest_id": .string("800050"),
        "card": .object([
          "legacy": .object([
            "binding_values": .array([
              .object([
                "key": .string("choice1_label"),
                "value": .object(["type": .string("STRING"), "string_value": .string("Yes")]),
              ]),
              .object([
                "key": .string("choice2_label"),
                "value": .object(["type": .string("STRING"), "string_value": .string("No")]),
              ]),
            ])
          ])
        ]),
      ])
      let firstPoll = writes.apply(to: pollPayload, account: first)
      let secondPoll = writes.apply(to: pollPayload, account: second)
      let firstBindings = firstPoll.at(["card", "legacy", "binding_values"])?.arrayValue ?? []
      let secondBindings = secondPoll.at(["card", "legacy", "binding_values"])?.arrayValue ?? []
      #expect(firstBindings.contains { $0.at(["key"]) == .string("selected_choice") })
      #expect(!secondBindings.contains { $0.at(["key"]) == .string("selected_choice") })
    }
  }
#endif
