import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

private actor ReplyManagementStub: ReplyPermissionManaging {
  private(set) var writes = 0
  private(set) var reads = 0
  private var wait: CheckedContinuation<Void, Never>?
  var held: Bool
  var fail: Bool
  var error: PostManagementError?
  init(held: Bool = false, fail: Bool = false, error: PostManagementError? = nil) {
    self.held = held
    self.fail = fail
    self.error = error
  }
  func refresh(_ target: PostManagementTarget) -> ReplyPermissionSnapshot {
    reads += 1
    return ReplyPermissionSnapshot(target: target, control: .everyone, canChange: true)
  }
  func change(_ desired: ReplyPermission, target: PostManagementTarget) async throws
    -> ReplyPermissionSnapshot
  {
    writes += 1
    if held { await withCheckedContinuation { wait = $0 } }
    if let error { throw error }
    if fail { throw PostManagementError.unconfirmed }
    return ReplyPermissionSnapshot(target: target, control: desired.control, canChange: true)
  }
  func finish() {
    wait?.resume()
    wait = nil
  }
}
private actor PinManagementStub: ProfilePostPinManaging {
  private(set) var writes = 0
  var pin: ProfilePostPin = .none
  var held: Bool
  var fail: Bool
  private var wait: CheckedContinuation<Void, Never>?
  init(held: Bool = false, fail: Bool = false) {
    self.held = held
    self.fail = fail
  }
  func refresh(_ target: PostManagementTarget) -> ProfilePostPinSnapshot {
    ProfilePostPinSnapshot(target: target, pin: pin)
  }
  func change(_ pinning: Bool, from expected: ProfilePostPinSnapshot) async throws
    -> ProfilePostPinSnapshot
  {
    writes += 1
    if held { await withCheckedContinuation { wait = $0 } }
    if fail { throw PostManagementError.unconfirmed }
    pin = pinning ? .post(expected.target.post) : .none
    return ProfilePostPinSnapshot(target: expected.target, pin: pin)
  }
  func finish() {
    wait?.resume()
    wait = nil
  }
}
private actor HiddenManagementStub: HiddenReplyManaging {
  private(set) var writes = 0
  private var wait: CheckedContinuation<Void, Never>?
  let held: Bool
  let initial: HiddenReplyState
  let fail: Bool
  init(held: Bool = false, initial: HiddenReplyState = .visible, fail: Bool = false) {
    self.held = held
    self.initial = initial
    self.fail = fail
  }
  func refresh(_ target: HiddenReplyTarget) -> HiddenReplySnapshot {
    HiddenReplySnapshot(target: target, state: initial)
  }
  func change(_ hidden: Bool, from expected: HiddenReplySnapshot) async throws
    -> HiddenReplySnapshot
  {
    writes += 1
    if held { await withCheckedContinuation { wait = $0 } }
    if fail { throw PostManagementError.unconfirmed }
    return HiddenReplySnapshot(target: expected.target, state: hidden ? .hidden : .visible)
  }
  func finish() {
    wait?.resume()
    wait = nil
  }
}
@MainActor struct PostManagementModelTests {
  private let owner = AccountRef(id: AccountID(userID: "owner"), sessionGeneration: 1)
  private var target: PostManagementTarget {
    PostManagementTarget(owner: owner, post: PostIdentity(postID: "post"))
  }
  @Test func replyRequiresAReadAndAnUnknownFailureRequiresAnotherRead() async {
    let stub = ReplyManagementStub(fail: true)
    let model = ReplyPermissionsModel(manager: stub, owner: owner)
    #expect(await !model.change(.following, target: target))
    #expect(await stub.writes == 0)
    await model.refresh(target)
    #expect(await !model.change(.following, target: target))
    #expect(model.failed.contains(target.post) && model.values[target.post] != nil)
    #expect(await !model.change(.following, target: target))
    #expect(await stub.writes == 1)
    await model.refresh(target)
    #expect(!model.failed.contains(target.post) && model.values[target.post]?.control == .everyone)
  }
  @Test func aServerRefusalKeepsItsBusinessCodeWhileUnknownStaysUnknown() async {
    let refusal = ReplyManagementStub(error: .refused(496))
    let refused = ReplyPermissionsModel(manager: refusal, owner: owner)
    await refused.refresh(target)
    #expect(await !refused.change(.network, target: target))
    #expect(refused.failure(for: target.post) == .refused(496))
    let unknownStub = ReplyManagementStub(error: .unknown)
    let unknown = ReplyPermissionsModel(manager: unknownStub, owner: owner)
    await unknown.refresh(target)
    #expect(await !unknown.change(.network, target: target))
    #expect(unknown.failure(for: target.post) == .unknown)
  }

  @Test func switchingAccountsRejectsLateReplyAndPinResultsAndDuplicateTaps() async {
    let reply = ReplyManagementStub(held: true)
    let model = ReplyPermissionsModel(manager: reply, owner: owner)
    await model.refresh(target)
    let task = Task { await model.change(.following, target: target) }
    for _ in 0..<200 where await reply.writes == 0 { await Task.yield() }
    #expect(await !model.change(.following, target: target))
    model.invalidate()
    await reply.finish()
    #expect(await !task.value)
    #expect(model.values.isEmpty && model.pending.isEmpty && model.failed.isEmpty)
    #expect(await reply.writes == 1)
    let pins = PinManagementStub(held: true)
    let pinModel = ProfilePostPinModel(manager: pins, owner: owner)
    await pinModel.refresh(target)
    let pinTask = Task { await pinModel.change(true, target: target) }
    for _ in 0..<200 where await pins.writes == 0 { await Task.yield() }
    #expect(await !pinModel.change(true, target: target))
    let another = PostManagementTarget(owner: owner, post: PostIdentity(postID: "another"))
    await pinModel.refresh(another)
    #expect(await !pinModel.change(true, target: another))
    pinModel.invalidate()
    await pins.finish()
    #expect(await !pinTask.value)
    #expect(pinModel.values.isEmpty && pinModel.pending.isEmpty && pinModel.failed.isEmpty)
    #expect(await pins.writes == 1)
  }
  @Test func oneConfirmedProfilePinUpdatesPreviouslyCheckedPostsAndUnknownResultsDoNotPersist()
    async
  {
    let stub = PinManagementStub()
    let model = ProfilePostPinModel(manager: stub, owner: owner)
    let other = PostManagementTarget(owner: owner, post: PostIdentity(postID: "another-post"))
    await model.refresh(target)
    await model.refresh(other)
    #expect(await model.change(true, target: target))
    #expect(model.values[other.post]?.pin == .post(target.post))
    #expect(await model.change(true, target: other))
    #expect(model.values[target.post]?.pin == .post(other.post))
    #expect(await model.change(false, target: other))
    #expect(model.values[target.post]?.pin == ProfilePostPin.none)
    let failed = ProfilePostPinModel(manager: PinManagementStub(fail: true), owner: owner)
    await failed.refresh(target)
    #expect(await !failed.change(true, target: target))
    #expect(failed.failed.contains(target.post) && failed.values[target.post] != nil)
    #expect(await !failed.change(true, target: target))
  }
  @Test func updatesStayWithinTheExactRetainedSessionAndDoNotAffectUnrelatedQueries() {
    let updates = PostManagementUpdates()
    updates.retain([owner])
    let post = QueryIdentity(account: owner.id, timeline: .post, owner: target.post.postID)
    let otherPost = QueryIdentity(account: owner.id, timeline: .post, owner: "another-post")
    let profile = QueryIdentity(account: owner.id, timeline: .user, owner: owner.id.userID)
    updates.confirm(target.post, owner: owner, profileChanged: true)
    #expect(updates.version(post, owner: owner) == 1)
    #expect(updates.version(profile, owner: owner) == 1)
    #expect(updates.version(otherPost, owner: owner) == 0)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    updates.retain([replacement])
    updates.confirm(target.post, owner: owner, profileChanged: true)
    #expect(updates.version(post, owner: owner) == 0)
    #expect(updates.version(post, owner: replacement) == 0)
  }
  @Test func retainedPageDetectsChangesMissedWhileCoveredWithoutRepeatingOrCrossingOwners() {
    let updates = PostManagementUpdates()
    updates.retain([owner])
    let directory = QueryIdentity(
      account: owner.id, timeline: .hiddenReplies, owner: target.post.postID)
    var consumed = PostManagementPageRevision()
    let initial = consumed.changed(query: directory, owner: owner, version: 0)
    #expect(!initial)
    // The page receives no callbacks while the detail above it hides and restores a reply.
    updates.confirm(target.post, owner: owner, profileChanged: false)
    updates.confirm(target.post, owner: owner, profileChanged: false)
    let returning = consumed.changed(
      query: directory, owner: owner, version: updates.version(directory, owner: owner))
    #expect(returning)
    let repeatedAppearance = consumed.changed(
      query: directory, owner: owner, version: updates.version(directory, owner: owner))
    #expect(!repeatedAppearance)
    let another = QueryIdentity(
      account: owner.id, timeline: .hiddenReplies, owner: "another-root")
    let changedQuery = consumed.changed(query: another, owner: owner, version: 0)
    #expect(!changedQuery)
    let firstReturnToOriginal = consumed.changed(query: directory, owner: owner, version: 2)
    #expect(!firstReturnToOriginal)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    let changedOwner = consumed.changed(query: directory, owner: replacement, version: 0)
    #expect(!changedOwner)
    let replacementChange = consumed.changed(query: directory, owner: replacement, version: 1)
    #expect(replacementChange)
  }
  @Test func hiddenReplyUnknownAndFailedStatesKeepTheirValueAndLateWritesCannotCrossAccounts()
    async
  {
    let target = HiddenReplyTarget(
      owner: owner, root: self.target.post, reply: PostIdentity(postID: "reply"))
    // A reply beyond the directory's first page can still be hidden.
    let unknown = HiddenManagementStub(initial: .unknown)
    let unknownModel = HiddenReplyModel(manager: unknown, owner: owner)
    await unknownModel.refresh(target)
    #expect(await unknownModel.change(true, target: target))
    #expect(await unknown.writes == 1)
    // A failed write keeps the last confirmed state and may be tried again.
    let failed = HiddenManagementStub(fail: true)
    let failedModel = HiddenReplyModel(manager: failed, owner: owner)
    await failedModel.refresh(target)
    #expect(await !failedModel.change(true, target: target))
    #expect(await !failedModel.change(true, target: target))
    #expect(await failed.writes == 2)
    #expect(failedModel.values[target] != nil && failedModel.failed.contains(target))
    await failedModel.refresh(target)
    #expect(!failedModel.failed.contains(target))
    let held = HiddenManagementStub(held: true)
    let model = HiddenReplyModel(manager: held, owner: owner)
    await model.refresh(target)
    let task = Task { await model.change(true, target: target) }
    for _ in 0..<200 where await held.writes == 0 { await Task.yield() }
    #expect(await !model.change(true, target: target))
    model.invalidate()
    await held.finish()
    #expect(await !task.value)
    #expect(
      model.values.isEmpty && model.pending.isEmpty && model.failed.isEmpty
        && model.cacheFailed.isEmpty)
    #expect(await held.writes == 1)
  }
  @Test func reportHandoffStaysOnTheExactHTTPSPostAndHasNoPaidOrOtherAccountDestination() throws {
    let post = PostIdentity(postID: "123456789")
    #expect(PostReportPage.allows(URL(string: "https://x.com/i/status/123456789")!, post: post))
    #expect(
      PostReportPage.allows(URL(string: "https://x.com/someone/status/123456789")!, post: post))
    for text in [
      "http://x.com/i/status/123456789", "https://x.com/i/status/987654321",
      "https://x.com/i/premium_sign_up", "https://x.com/settings", "https://x.com/home",
      "https://x.com:443/i/status/123456789", "https://example.com/i/status/123456789",
      "https://user@x.com/i/status/123456789", "javascript:alert(1)",
    ] {
      #expect(!PostReportPage.allows(URL(string: text)!, post: post))
    }
  }
}
