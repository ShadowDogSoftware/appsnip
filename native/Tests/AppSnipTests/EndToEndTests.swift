import XCTest

@testable import AppSnip

// The whole path from a scan to a deleted app: the app's own logic, the real scanner and
// remover programs, and a pretend iPhone speaking the real protocol.
final class EndToEndTests: XCTestCase {
  private let agreed = RemovalChecks(
    personal: true, backedUp: true, savedData: true, keepsAccess: true)

  private let everyday: [FakePhone.App] = [
    .init("Tiny Racer", appBytes: 900_000_000), .init("Sample Bank", appBytes: 700_000_000),
    .init("Star Map", appBytes: 500_000_000), .init("Photo Lab", appBytes: 300_000_000),
    .init("Clip", appClip: true), .init("Office Tools", kind: "Managed"),
    .init("Settings", "com.apple.Preferences", kind: "System"), .init(nil, "example.no-name"),
  ]

  private func history() -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    return folder
  }

  @MainActor
  private func open(
    _ phone: FakePhone, history: URL, keeps: TestKeepStore = TestKeepStore(),
    authorize: @escaping @MainActor (String) async -> OwnerCheck = { _ in .verified }
  ) -> AppModel {
    let helpers = phone.helpers
    return AppModel(
      readUSB: { try USBReader.scan($0, helpers: helpers) }, keepStore: keeps,
      removalStore: LocalRemovalStore(directory: history), authorizeRemoval: authorize,
      removeApp: { AppRemover.remove($0, helpers: helpers) })
  }

  @MainActor
  private func settle(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line)
    async throws
  {
    for _ in 0..<3000 {
      if !model.busy && !model.checkingOwner { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out", file: file, line: line)
  }

  @MainActor
  private func scan(_ model: AppModel) async throws {
    if model.source == .usb { model.refresh() }
    model.scanUSB()
    try await settle(model)
  }

  @MainActor
  private func delete(_ names: [String], in model: AppModel) async throws {
    for app in model.apps where names.contains(app.displayLabel) { model.toggleStorageReview(app) }
    model.planRemoval()
    model.confirmRemoval(try XCTUnwrap(model.removalPlan), checks: agreed)
    try await settle(model)
  }

  @MainActor
  func testScanChooseApproveDeleteAndCheckAgain() async throws {
    let phone = try FakePhone(everyday)
    let folder = history()
    // How many deletions the phone had been asked for at each authentication.
    var prompts = [Int]()
    let model = open(phone, history: folder) { _ in
      prompts.append((try? phone.requests().count) ?? -1)
      return .verified
    }
    try await scan(model)
    XCTAssertNil(model.error)
    XCTAssertEqual(model.deviceName, "Test phone")
    XCTAssertEqual(model.apps.count, 6)
    XCTAssertEqual(
      Set(model.systemItems.map(\.id)), ["com.apple.Preferences", "example.office-tools"])
    let racer = try XCTUnwrap(model.apps.first { $0.name == "Tiny Racer" })
    XCTAssertEqual(racer.totalBytes, 905_000_000)
    XCTAssertEqual(racer.versionLabel, "v1.0 (1)")
    XCTAssertNotNil(racer.icon)
    XCTAssertEqual(model.apps.first { $0.name == "Sample Bank" }?.decision, .sensitive)
    for app in model.apps { model.toggleStorageReview(app) }
    XCTAssertEqual(
      Set(model.deletableApps.map(\.name)), ["Tiny Racer", "Sample Bank", "Star Map", "Photo Lab"])
    model.toggleStorageReview(try XCTUnwrap(model.apps.first { $0.name == "Photo Lab" }))

    model.planRemoval()
    let plan = try XCTUnwrap(model.removalPlan)
    model.confirmRemoval(plan, checks: agreed)
    try await settle(model)
    let expected = plan.apps.map(\.id)
    XCTAssertEqual(expected.count, 3)
    XCTAssertEqual(try phone.requests(), expected, "One request per app, in order.")
    XCTAssertEqual(
      Set(try phone.installed()),
      [
        "example.photo-lab", "example.clip", "example.office-tools", "com.apple.Preferences",
        "example.no-name",
      ])
    XCTAssertEqual(prompts, [0], "One authentication, before anything is sent.")
    XCTAssertEqual(model.removals.map(\.outcome), [.removed, .removed, .removed])
    XCTAssertEqual(model.removals.last?.availableBefore, 5_000_000_000)
    XCTAssertEqual(model.removals.first?.availableAfter, 7_115_000_000)
    XCTAssertFalse(model.needsRescan)
    XCTAssertEqual(try LocalRemovalStore(directory: folder).load(), model.removals)

    // The list kept in memory matches what a new scan finds.
    let remaining = model.apps
    try await scan(model)
    XCTAssertEqual(Set(model.apps.map(\.id)), Set(remaining.map(\.id)))
    XCTAssertEqual(model.changes?.absent.count, 0)
    try await delete(["Photo Lab"], in: model)
    XCTAssertEqual(try phone.requests().last, "example.photo-lab")
    XCTAssertEqual(prompts, [0, 3])
    XCTAssertEqual(open(phone, history: folder).removals.count, 4, "History survives a restart.")
  }

  @MainActor
  func testRefusalSkipsOneAppAndCarriesOn() async throws {
    let phone = try FakePhone(everyday)
    phone.deletions = ["example.sample-bank": "refuse"]
    try phone.update()
    let model = open(phone, history: history())
    try await scan(model)
    try await delete(["Tiny Racer", "Sample Bank", "Star Map"], in: model)
    XCTAssertEqual(try phone.requests().count, 3)
    XCTAssertEqual(
      Dictionary(uniqueKeysWithValues: model.removals.map { ($0.name, $0.outcome) }),
      ["Tiny Racer": .removed, "Sample Bank": .refused, "Star Map": .removed])
    XCTAssertTrue(try phone.installed().contains("example.sample-bank"))
    XCTAssertEqual(model.deletableApps.map(\.name), ["Sample Bank"])
    XCTAssertFalse(model.needsRescan)
  }

  @MainActor
  func testCablePulledDuringDeletionStopsAndRecovers() async throws {
    let phone = try FakePhone(everyday)
    phone.deletions = ["example.sample-bank": "unplug"]
    try phone.update()
    let model = open(phone, history: history())
    try await scan(model)
    try await delete(["Tiny Racer", "Sample Bank", "Star Map"], in: model)
    XCTAssertEqual(try phone.requests(), ["example.tiny-racer", "example.sample-bank"])
    XCTAssertEqual(model.removals.map(\.outcome), [.unknown, .removed])
    XCTAssertTrue(model.needsRescan)
    XCTAssertFalse(model.canRemove)
    XCTAssertNotNil(model.removalNote)

    try await scan(model)
    XCTAssertEqual(model.error, ScanError.noPhone.localizedDescription)
    XCTAssertFalse(model.canRemove)
    model.error = nil

    phone.apps.removeAll { ["Tiny Racer", "Sample Bank"].contains($0.name) }
    phone.deletions = [:]
    try phone.update()
    try await scan(model)
    XCTAssertNil(model.error)
    XCTAssertEqual(model.deletableApps.map(\.name), ["Star Map"], "The list survives.")
    XCTAssertNil(model.removalPlan)
    XCTAssertEqual(try phone.requests().count, 2, "Reconnecting never resumes a deletion.")
    model.planRemoval()
    model.confirmRemoval(try XCTUnwrap(model.removalPlan), checks: agreed)
    try await settle(model)
    XCTAssertEqual(model.removals.first?.outcome, .removed)
    XCTAssertFalse(try phone.installed().contains("example.star-map"))
  }

  @MainActor
  func testUnconfirmedResultsAreNeverShownAsDeleted() async throws {
    for action in ["hang-up", "ignore", "update-another"] {
      let phone = try FakePhone(everyday)
      phone.deletions = ["example.star-map": action]
      try phone.update()
      let model = open(phone, history: history())
      try await scan(model)
      try await delete(["Star Map", "Photo Lab"], in: model)
      XCTAssertEqual(model.removals.map(\.outcome), [.unknown], action)
      XCTAssertEqual(try phone.requests(), ["example.star-map"], action)
      XCTAssertTrue(model.needsRescan, action)
    }
  }

  @MainActor
  func testChangesAfterTheScanSendNothing() async throws {
    let changes: [(String, (FakePhone) -> Void)] = [
      ("updated", { $0.apps[0].version = "2.0" }), ("installed", { $0.apps.append(.init("New")) }),
      ("already gone", { $0.apps.removeFirst() }),
      ("another iPhone", { $0.udids = ["00008140-FFFFFFFFFFFFFFFF"] }),
      ("a second iPhone", { $0.udids.append("00008140-FFFFFFFFFFFFFFFF") }),
      ("unplugged", { $0.udids = [] }), ("locked", { $0.locked = true }),
      ("untrusted", { $0.trusted = false }), ("incomplete list", { $0.truncate = 4 }),
    ]
    let phone = try FakePhone(everyday)
    for (name, change) in changes {
      (phone.apps, phone.udids) = (everyday, [FakePhone.udid])
      (phone.locked, phone.trusted, phone.truncate) = (false, true, nil)
      try phone.update()
      let model = open(phone, history: history())
      try await scan(model)
      XCTAssertNil(model.error, name)
      change(phone)
      try phone.update()
      try await delete(["Tiny Racer", "Star Map"], in: model)
      XCTAssertEqual(model.removals.map(\.outcome), [.notSent], name)
      XCTAssertEqual(try phone.requests(), [], name)
    }
  }

  @MainActor
  func testScanProblemsAreExplained() async throws {
    let phone = try FakePhone(everyday)
    let problems: [(ScanError, (FakePhone) -> Void)] = [
      (.noPhone, { $0.udids = [] }), (.multipleDevices, { $0.udids += ["00008140-FFFF"] }),
      (.phoneLocked, { $0.locked = true }), (.trust, { $0.trusted = false }),
      (.usbInventory, { $0.truncate = 4 }), (.usbInventory, { $0.apps = [] }),
    ]
    for (expected, change) in problems {
      (phone.apps, phone.udids) = (everyday, [FakePhone.udid])
      (phone.locked, phone.trusted, phone.truncate) = (false, true, nil)
      change(phone)
      try phone.update()
      let model = open(phone, history: history())
      try await scan(model)
      XCTAssertEqual(model.error, expected.localizedDescription)
      XCTAssertEqual(model.source, .none)
      XCTAssertTrue(model.apps.isEmpty)
    }
  }

  @MainActor
  func testRefreshRejectsAnotherPhoneAndSwitchingStartsOver() async throws {
    let phone = try FakePhone(everyday)
    let model = open(phone, history: history())
    try await scan(model)
    let apps = model.apps
    phone.udids = ["00008140-FFFFFFFFFFFFFFFF"]
    phone.apps = [.init("Other App")]
    try phone.update()
    try await scan(model)
    XCTAssertEqual(model.error, ScanError.differentPhone.localizedDescription)
    XCTAssertTrue(model.stale)
    XCTAssertEqual(model.apps, apps)
    XCTAssertFalse(model.canRemove)
    model.error = nil
    model.refresh()
    model.switchPhone()
    try await settle(model)
    XCTAssertEqual(model.apps.map(\.name), ["Other App"])
    XCTAssertNil(model.changes)
  }

  @MainActor
  func testStopFinishesTheCurrentAppOnly() async throws {
    let phone = try FakePhone(everyday)
    phone.deletions = ["example.tiny-racer": "wait"]
    try phone.update()
    let model = open(phone, history: history())
    try await scan(model)
    for app in model.apps where ["Tiny Racer", "Star Map"].contains(app.name) {
      model.toggleStorageReview(app)
    }
    model.planRemoval()
    model.confirmRemoval(try XCTUnwrap(model.removalPlan), checks: agreed)
    for _ in 0..<1000 {
      if try !phone.requests().isEmpty { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(model.removals.map(\.outcome), [.started], "Saved before the phone answers.")
    model.stopRemoval()
    try phone.release()
    try await settle(model)
    XCTAssertEqual(model.removals.map(\.outcome), [.removed])
    XCTAssertEqual(try phone.requests(), ["example.tiny-racer"])
    XCTAssertTrue(try phone.installed().contains("example.star-map"))
  }

  @MainActor
  func testKeptAppsStayProtectedAfterARestart() async throws {
    let phone = try FakePhone(everyday)
    let keeps = TestKeepStore()
    let first = open(phone, history: history(), keeps: keeps)
    try await scan(first)
    first.setKeep(.always, for: try XCTUnwrap(first.apps.first { $0.name == "Star Map" }))
    XCTAssertNil(first.error)
    let second = open(phone, history: history(), keeps: keeps)
    try await scan(second)
    let kept = try XCTUnwrap(second.apps.first { $0.name == "Star Map" })
    XCTAssertTrue(kept.alwaysKept)
    second.toggleStorageReview(kept)
    XCTAssertFalse(second.canRemove)
  }

  @MainActor
  func testLargePhone() async throws {
    let phone = try FakePhone(
      (0..<400).map { .init("App \($0)") } + [.init("System", "com.apple.x", kind: "System")])
    phone.page = 37
    try phone.update()
    let model = open(phone, history: history())
    try await scan(model)
    XCTAssertNil(model.error)
    XCTAssertEqual(model.apps.count, 400)
    try await delete((0..<12).map { "App \($0)" }, in: model)
    XCTAssertEqual(model.removals.count, 12)
    XCTAssertTrue(model.removals.allSatisfy { $0.outcome == .removed })
    XCTAssertEqual(try phone.installed().count, 389)
  }

  @MainActor
  func testAgentSuggestionToOwnerApprovedDeletion() async throws {
    let phone = try FakePhone(everyday)
    let model = open(phone, history: history())
    try await scan(model)
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    let agent = try AgentProcess(name: "Helper")
    async let list = agent.call("list_apps")
    for _ in 0..<500 where model.agentRequest == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    model.answerAgent(try XCTUnwrap(model.agentRequest), allow: true)
    let apps = try await list.apps
    let picks = apps.filter { ["Star Map", "Photo Lab"].contains($0["name"] as? String) }
    let reply = try await agent.call(
      "suggest_apps", references: picks.compactMap { $0["reference"] as? String })
    XCTAssertNil(reply.error)
    XCTAssertEqual(try phone.requests(), [], "A suggestion deletes nothing.")
    model.reviewDraft()
    model.planRemoval()
    model.confirmRemoval(try XCTUnwrap(model.removalPlan), checks: agreed)
    try await settle(model)
    XCTAssertEqual(Set(try phone.requests()), ["example.star-map", "example.photo-lab"])
    let after = try await agent.call("list_apps").apps
    XCTAssertEqual(Set(after.compactMap { $0["name"] as? String }), ["Tiny Racer", "Sample Bank"])
  }
}
