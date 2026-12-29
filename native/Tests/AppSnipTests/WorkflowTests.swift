import CryptoKit
import Foundation
import XCTest
import os

@testable import AppSnip

extension DemoStep {
  fileprivate func observation(_ apps: [PhoneApp], reply: DemoObservation.Reply = .completed)
    -> DemoObservation
  {
    DemoObservation(stepID: id, phoneID: phoneID, reply: reply, complete: true, apps: apps)
  }

  fileprivate var remaining: [PhoneApp] { inventory.filter { $0.id != target.id } }
}

final class TestKeepStore: KeepStore {
  var data: Data?
  var failRead = false
  var failWrite = false

  func load() throws -> KeepRules? {
    if failRead { throw ScanError.unavailable }
    return try data.map { try JSONDecoder().decode(KeepRules.self, from: $0) }
  }

  func save(_ rules: KeepRules, replacing previous: KeepRules) throws {
    guard !failWrite, try load() == (previous.isEmpty ? nil : previous) else {
      throw ScanError.unavailable
    }
    data = rules.isEmpty ? nil : try JSONEncoder().encode(rules)
  }
}

func storageReviewFixture() throws -> Inventory {
  let json = """
    {"appCount":5,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 3, count: 32).base64EncodedString())",
     "keepTag":"\(Data(repeating: 8, count: 32).base64EncodedString())",
     "phone":{"product":"iPhone17,1","name":"Test phone","osVersion":"27.3"},"apps":[
      {"bundleId":"example.trails","name":"Pocket Trails","version":"2.1","build":"15","applicationType":"User","keepById":true,"protected":true,"unverifiedStorage":{"staticDiskUsage":130000000,"dynamicDiskUsage":1570000000}},
      {"bundleId":"example.notes","name":"Sketch Notes","applicationType":"User","keepById":true,"protected":true,"unverifiedStorage":{"staticDiskUsage":81000000}},
      {"bundleId":"example.bank","name":"Sample Bank","applicationType":"User","keepById":true,"protected":true,"reason":"Sensitive category signal"},
      {"bundleId":"example.work","name":"Office Tools","applicationType":"User","keepById":true,"protected":true,"reason":"Work or managed"},
      {"bundleId":"example.helper","applicationType":"System","keepById":true,"protected":true}
    ]}
    """
  return try InventoryReader.decode(Data(json.utf8))
}

func reviewedPhoneFixture(_ request: Data) throws -> Inventory {
  let fresh = request.count == 65
  let ids = [
    "smaller", "larger", "missing", "case", "system", "kept", "update", "partial", "unknown",
    "unchosen",
  ]
  let rows: [[String: Any]] = ids.compactMap { name in
    if !fresh && name == "missing" { return nil }
    let id = !fresh && name == "case" ? "Case" : name
    var sizes = ["staticDiskUsage": 100_000_000, "dynamicDiskUsage": 500_000_000]
    if !fresh {
      if name == "smaller" { sizes["dynamicDiskUsage"] = 0 }
      if name == "larger" { sizes["dynamicDiskUsage"] = 700_000_000 }
      if name == "partial" { sizes["dynamicDiskUsage"] = nil }
    }
    var row: [String: Any] = [
      "bundleId": "example.\(id)", "name": "Sample \(name)", "version": "1.0",
      "applicationType": !fresh && name == "system" ? "System" : "User",
      "keepById": true, "protected": true, "unverifiedStorage": sizes,
    ]
    if name != "unknown" { row["build"] = !fresh && name == "update" ? "2" : "1" }
    if !fresh && name == "kept" { row["reason"] = "Work or managed" }
    return row
  }
  let data = try JSONSerialization.data(withJSONObject: [
    "appCount": rows.count, "unmatchedKeeps": 0, "apps": rows,
    "usbTag": Data(repeating: 7, count: 32).base64EncodedString(),
  ])
  return try InventoryReader.decode(data)
}

final class WorkflowTests: XCTestCase {
  @MainActor
  func testAlwaysKeepIsBoundToThePhoneAcrossSessionsAndReinstalls() async throws {
    let store = TestKeepStore()
    let device = OSAllocatedUnfairLock(initialState: "ABCD-1234")
    let installed = OSAllocatedUnfairLock(initialState: true)
    let reader: @Sendable (Data) throws -> Inventory = { request in
      guard request.count == 65 || request.count == 97 else { throw ScanError.invalid }
      let phone = device.withLock { Data($0.utf8) }
      let key = SymmetricKey(data: request[33..<65])
      var scan = try storageReviewFixture()
      scan.keepTag = Data(HMAC<SHA256>.authenticationCode(for: phone, using: key))
      if !installed.withLock({ $0 }) { scan.apps.removeFirst() }
      return scan
    }
    let model = AppModel(readUSB: reader, keepStore: store)
    model.scanUSB()
    try await waitForCompletion(model)
    let target = try XCTUnwrap(model.apps.first)
    model.setKeep(.connection, for: model.apps[1])
    model.setKeep(.always, for: try XCTUnwrap(model.apps.first { $0.id == "example.work" }))
    XCTAssertNil(store.data)
    model.toggleStorageReview(target)
    model.setKeep(.always, for: target)
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    XCTAssertTrue(try XCTUnwrap(model.apps.first).alwaysKept)
    let payload = try XCTUnwrap(store.data)
    for text in [target.id, target.name, "ABCD-1234", "Test phone"] {
      XCTAssertNil(payload.range(of: Data(text.utf8)))
    }
    model.disconnect()

    let reopened = AppModel(readUSB: reader, keepStore: store)
    reopened.scanUSB()
    try await waitForCompletion(reopened)
    let saved = AppFilters(policy: .savedKeeps)
    XCTAssertEqual(reopened.apps.filter(saved.matches).map(\.id), [target.id])
    XCTAssertTrue(reopened.apps[1].canReviewStorage)
    installed.withLock { $0 = false }
    reopened.refresh()
    reopened.scanUSB()
    try await waitForCompletion(reopened)
    XCTAssertTrue(reopened.apps.filter(saved.matches).isEmpty)
    installed.withLock { $0 = true }
    reopened.refresh()
    reopened.scanUSB()
    try await waitForCompletion(reopened)
    XCTAssertEqual(reopened.apps.filter(saved.matches).map(\.id), [target.id])
    reopened.toggleStorageReview(target)
    XCTAssertTrue(reopened.storageReviewIDs.isEmpty)
    device.withLock { $0 = "ABCD-5678" }
    reopened.refresh()
    reopened.switchPhone()
    try await waitForCompletion(reopened)
    XCTAssertTrue(reopened.apps.filter(saved.matches).isEmpty)
    reopened.setKeep(.always, for: reopened.apps[1])
    device.withLock { $0 = "ABCD-1234" }
    reopened.refresh()
    reopened.switchPhone()
    try await waitForCompletion(reopened)
    XCTAssertEqual(reopened.apps.filter(saved.matches).map(\.id), [target.id])
    XCTAssertTrue(reopened.apps.allSatisfy { $0.isProtected && !$0.canSelect })
  }

  @MainActor
  func testRefreshRejectsChangedKeepIdentityEvenWhenScanTagMatches() async throws {
    let model = AppModel(
      readUSB: { request in
        var scan = try storageReviewFixture()
        if request.count == 97 { scan.keepTag = Data(repeating: 4, count: 32) }
        return scan
      }, keepStore: TestKeepStore())
    model.scanUSB()
    try await waitForCompletion(model)
    model.setKeep(.always, for: try XCTUnwrap(model.apps.first))
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertTrue(model.stale)
    XCTAssertEqual(model.error, ScanError.phoneMismatch.localizedDescription)
    XCTAssertTrue(try XCTUnwrap(model.apps.first).alwaysKept)
    XCTAssertNil(model.changes)
  }

  @MainActor
  func testFailedKeepSaveDoesNotClaimSuccessAndUnreadableRulesBlockReview() async throws {
    let store = TestKeepStore()
    let model = AppModel(readUSB: { _ in try storageReviewFixture() }, keepStore: store)
    model.scanUSB()
    try await waitForCompletion(model)
    let target = try XCTUnwrap(model.apps.first)
    model.toggleStorageReview(target)
    store.failWrite = true
    model.setKeep(.always, for: target)
    XCTAssertNotNil(model.error)
    XCTAssertNil(store.data)
    XCTAssertEqual(model.storageReviewApps, [target])
    store.failWrite = false
    model.setKeep(.always, for: target)
    let saved = try XCTUnwrap(store.data)
    store.failRead = true
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertTrue(model.keepsUnavailable)
    XCTAssertFalse(model.apps.isEmpty)
    XCTAssertTrue(model.apps.allSatisfy { $0.isProtected && !$0.canReviewStorage })
    model.setKeep(.always, for: target)
    XCTAssertEqual(store.data, saved)
    store.failRead = false
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertFalse(model.keepsUnavailable)
    XCTAssertTrue(try XCTUnwrap(model.apps.first).alwaysKept)
    XCTAssertTrue(model.apps[1].canReviewStorage)
  }

  @MainActor
  func testForgettingOnePersonalKeepNeverClearsOtherRulesOrTheCurrentProtection() async throws {
    let store = TestKeepStore()
    let model = AppModel(readUSB: { _ in try storageReviewFixture() }, keepStore: store)
    model.scanUSB()
    try await waitForCompletion(model)
    let first = try XCTUnwrap(model.apps.first)
    let second = model.apps[1]
    model.setKeep(.always, for: first)
    model.setKeep(.always, for: second)
    model.setKeep(.forget, for: first)
    XCTAssertEqual(model.apps.filter(\.alwaysKept).count, 2, "Stale rows cannot edit keeps.")
    let current = try XCTUnwrap(model.apps.first)
    store.failWrite = true
    model.setKeep(.forget, for: current)
    XCTAssertTrue(try XCTUnwrap(model.apps.first).alwaysKept)
    store.failWrite = false
    model.setKeep(.forget, for: current)
    XCTAssertEqual(model.apps.filter(\.alwaysKept).map(\.id), [second.id])
    XCTAssertFalse(try XCTUnwrap(model.apps.first).canReviewStorage)
    model.disconnect()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertTrue(try XCTUnwrap(model.apps.first).canReviewStorage)
    XCTAssertEqual(model.apps.filter(\.alwaysKept).map(\.id), [second.id])
    XCTAssertTrue(model.apps.allSatisfy { $0.isProtected && !$0.canSelect })
  }

  func testCaseOnlyConflictProtectsWithoutAllowingEdits() throws {
    var rules = KeepRules()
    let phone = Data(repeating: 7, count: 32)
    try rules.set("example.Puzzle", phone: phone, remembered: true)
    XCTAssertEqual(rules.match("example.puzzle", phone: phone), .caseConflict)
    XCTAssertThrowsError(try rules.set("example.puzzle", phone: phone, remembered: false))
    XCTAssertEqual(rules.match("example.Puzzle", phone: phone), .exact)
  }

  @MainActor
  func testStorageReviewIsIndependentOfRemovalAndVisibility() async throws {
    let model = AppModel(
      readUSB: { _ in try storageReviewFixture() },
      checkOwner: { _ in
        XCTFail("Storage review cannot prompt for approval")
        return .denied
      })
    model.scanUSB()
    try await waitForCompletion(model)
    let all = model.apps + model.systemItems
    XCTAssertTrue(model.storageReviewApps.isEmpty)
    for app in all { model.toggleStorageReview(app) }
    XCTAssertEqual(
      Set(model.storageReviewApps.map(\.id)), ["example.trails", "example.bank", "example.notes"])
    XCTAssertTrue(model.apps.filter(AppFilters(policy: .reviewable).matches).isEmpty)
    let visible = model.apps.filter(AppFilters(storage: .unknown, policy: .storageReview).matches)
    XCTAssertEqual(Set(visible.map(\.id)), ["example.notes", "example.bank"])
    XCTAssertEqual(model.storageReviewIDs.subtracting(visible.map(\.id)), ["example.trails"])
    XCTAssertNil(model.storageReviewApps.sum(\.totalBytes))
    XCTAssertTrue(all.allSatisfy { $0.isProtected && !$0.canSelect })
    XCTAssertTrue(model.selected.isEmpty)
    XCTAssertFalse(model.canReview)
    model.simulateRemoval(
      review: model.demoReview, loss: true, recovered: model.storageReviewIDs, verifyOwner: true)
    XCTAssertFalse(model.checkingOwner)
    XCTAssertFalse(model.running)
    XCTAssertTrue(model.receipts.isEmpty)
    XCTAssertEqual(model.apps + model.systemItems, all)
    model.clearStorageReview()
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    model.loadDemo()
    model.toggleStorageReview(all[0])
    XCTAssertTrue(model.storageReviewIDs.isEmpty && model.selected.isEmpty)
  }

  @MainActor
  func testDeletableFilterIncludesSensitiveAppsWithoutChangingReview() async throws {
    let model = AppModel(readUSB: { _ in
      var inventory = try storageReviewFixture()
      let payload = """
        {"appCount":1,"unmatchedKeeps":0,"apps":[
          {"bundleId":"example.vpn","name":"Example VPN","version":"3","build":"4","applicationType":"User","protected":true,"keepById":true,"reason":"VPN keyword","unverifiedStorage":{"staticDiskUsage":230000000,"dynamicDiskUsage":21000000}}
        ]}
        """
      inventory.apps += try InventoryReader.decode(Data(payload.utf8)).apps
      return inventory
    })
    model.scanUSB()
    try await waitForCompletion(model)
    let vpn = try XCTUnwrap(model.apps.first { $0.decision == .checkAccess })
    model.toggleStorageReview(vpn)
    let original = model.storageReviewIDs
    var filters = AppFilters(policy: .deletable)
    XCTAssertEqual(model.apps.filter(filters.matches).map(\.id), ["example.trails", "example.vpn"])
    filters.storage = .large
    filters.query = "trails"
    XCTAssertEqual(model.apps.filter(filters.matches).count, 1)
    filters.activity = .active
    XCTAssertTrue(model.apps.filter(filters.matches).isEmpty)
    XCTAssertEqual(model.storageReviewIDs, original)
    XCTAssertEqual(model.storageReviewApps, [vpn])
    XCTAssertTrue(model.selected.isEmpty)
    XCTAssertEqual(model.deletableApps, [vpn])
    model.setKeep(.connection, for: vpn)
    XCTAssertEqual(
      model.apps.filter(AppFilters(policy: .deletable).matches).map(\.id), ["example.trails"])
    XCTAssertTrue(model.deletableApps.isEmpty)
  }

  @MainActor
  func testReviewedUSBAppsCompareOnlyMatchingReleasesOnTheSamePhone() async throws {
    let model = AppModel(readUSB: { try reviewedPhoneFixture($0) })
    model.scanUSB()
    try await waitForCompletion(model)
    for app in model.apps where app.id != "example.unchosen" { model.toggleStorageReview(app) }
    model.page = .review
    model.refresh()
    model.cancelDeviceChoice()
    XCTAssertEqual(model.page, .review)
    XCTAssertEqual(model.storageReviewIDs.count, 9)
    model.refresh()
    model.scanUSB()
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    try await waitForCompletion(model)
    let reviewed = try XCTUnwrap(model.changes?.reviewed)
    XCTAssertEqual(model.page, .review)
    XCTAssertEqual(
      reviewed.map(\.outcome),
      [
        .measured(-500_000_000), .measured(200_000_000), .notListed, .identityConflict, .restricted,
        .restricted, .updated, .unknownSize, .unknownVersion,
      ])
    XCTAssertFalse(reviewed.contains { $0.id == "example.unchosen" })
    XCTAssertEqual(reviewed.first?.now, 100_000_000)
    XCTAssertTrue(
      reviewed.filter { [.notListed, .identityConflict, .restricted].contains($0.outcome) }
        .allSatisfy { $0.now == nil })
    XCTAssertTrue(model.selected.isEmpty && !model.canReview && model.receipts.isEmpty)
    XCTAssertTrue(model.apps.allSatisfy { $0.isProtected && !$0.canSelect })
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertEqual(model.changes?.reviewed.count, 0)
    model.disconnect()
    XCTAssertNil(model.changes)
  }

  @MainActor
  func testTemporaryKeepSurvivesRefreshButNeverTransfersToAnotherPhone() async throws {
    let model = AppModel(readUSB: { _ in try storageReviewFixture() })
    model.scanUSB()
    try await waitForCompletion(model)
    let first = try XCTUnwrap(model.apps.first)
    let second = model.apps[1]
    model.toggleStorageReview(first)
    model.toggleStorageReview(second)
    model.setKeep(.connection, for: first)
    model.toggleStorageReview(first)
    XCTAssertEqual(model.storageReviewIDs, [second.id])
    XCTAssertEqual(model.apps.first?.decision, .protected)
    model.clearUsage()
    XCTAssertEqual(model.apps.first?.decision, .protected)
    model.refresh()
    model.cancelDeviceChoice()
    XCTAssertEqual(model.storageReviewIDs, [second.id])
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    XCTAssertEqual(model.apps.first?.decision, .protected)
    XCTAssertEqual(model.firstSuggestion, .unknown)
    model.toggleStorageReview(second)
    model.refresh()
    model.switchPhone()
    try await waitForCompletion(model)
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    XCTAssertNil(model.changes)
    XCTAssertEqual(model.apps.first?.decision, .data)
    XCTAssertTrue(model.apps.allSatisfy(\.isProtected))
  }

  @MainActor
  func testAccessWarningKeepSurvivesAbsenceAndUpdateWithoutRestoringReview() async throws {
    func snapshot(version: String?) throws -> Data {
      var rows: [[String: Any]] = [
        [
          "bundleId": "example.other", "applicationType": "User", "protected": true,
          "keepById": true,
        ]
      ]
      if let version {
        rows.append([
          "bundleId": "example.mail.vpn", "name": "Sample VPN", "applicationType": "User",
          "version": version, "reason": "VPN keyword", "protected": true, "keepById": true,
        ])
      }
      return try JSONSerialization.data(withJSONObject: [
        "appCount": rows.count, "apps": rows, "unmatchedKeeps": 0,
        "usbTag": Data(repeating: 9, count: 32).base64EncodedString(),
      ])
    }
    let scans = try OSAllocatedUnfairLock(initialState: [
      snapshot(version: "1"), snapshot(version: nil), snapshot(version: "2"),
    ])
    let model = AppModel(readUSB: { _ in
      let data = try scans.withLock { queue in
        guard !queue.isEmpty else { throw ScanError.unavailable }
        return queue.removeFirst()
      }
      return try InventoryReader.decode(data)
    })
    model.scanUSB()
    try await waitForCompletion(model)
    let flagged = try XCTUnwrap(model.apps.first { $0.decision == .checkAccess })
    model.toggleStorageReview(flagged)
    XCTAssertEqual(model.storageReviewApps, [flagged])
    model.setKeep(.connection, for: flagged)
    model.toggleStorageReview(try XCTUnwrap(model.apps.first { $0.id == "example.other" }))
    XCTAssertEqual(model.storageReviewIDs, ["example.other"])
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertEqual(model.changes?.absent.map(\.id), [flagged.id])
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    let returned = try XCTUnwrap(model.apps.first { $0.id == flagged.id })
    XCTAssertEqual(returned.version, "2")
    XCTAssertEqual(returned.decision, .protected)
    model.toggleStorageReview(flagged)
    model.toggleStorageReview(returned)
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    XCTAssertFalse(model.canReview)
    XCTAssertTrue(model.receipts.isEmpty)
  }

  func testRecommendationAloneCannotGrantDemoEligibility() throws {
    for category in ["Security", "Finance", "Health", "Work", "Travel"] {
      var app = try XCTUnwrap(Demo.inventory.apps.first { $0.category == category })
      app.decision = .remove
      app.activeDays = nil
      app.daysAgo = nil
      XCTAssertFalse(app.canSelect, category)
    }
    var candidate = try XCTUnwrap(Demo.inventory.apps.first(where: \.canSelect))
    candidate.alwaysKept = true
    XCTAssertFalse(candidate.canSelect)
    candidate.alwaysKept = false
    candidate.daysAgo = 1
    XCTAssertFalse(candidate.canSelect, "Contradictory evidence is not unknown activity.")
  }

  func testDemoEligibilityRequiresEveryPositiveFact() throws {
    let candidate = try XCTUnwrap(Demo.inventory.apps.first(where: \.canSelect))
    let checks: [(PhoneApp.RemovalBlocker, (inout PhoneApp) -> Void)] = [
      (.ownership, { $0.demoEligibility = nil }),
      (.ownership, { $0.demoEligibility?.personal = false }),
      (.management, { $0.demoEligibility?.unmanaged = false }),
      (.recovery, { $0.demoEligibility?.recovery = .unknown }),
      (.intent, { $0.demoEligibility?.noLongerNeeded = false }),
      (.identity, { $0.nameSource = .identifier }),
      (.activity, { $0.activeDays = 1 }),
      (.protected, { $0.alwaysKept = true }),
      (.readOnly, { $0.isUSBUserApp = true }),
    ]
    for (blocker, change) in checks {
      var app = candidate
      change(&app)
      XCTAssertEqual(app.removalBlocker, blocker)
      XCTAssertFalse(app.canSelect || app.canConfirmIntent)
      XCTAssertTrue(app.isProtected)
    }
  }

  @MainActor
  func testOwnerIntentDoesNotSelectOrOverrideProtections() async throws {
    let model = AppModel()
    model.loadDemo()
    let eligible = try XCTUnwrap(model.apps.first(where: \.canConfirmIntent))
    let protected = try XCTUnwrap(model.apps.first { $0.category == "Finance" })
    model.confirmIntent(protected)
    XCTAssertTrue(model.apps.contains(protected))
    model.confirmIntent(eligible)
    XCTAssertTrue(try XCTUnwrap(model.apps.first { $0.id == eligible.id }).canSelect)
    XCTAssertTrue(model.selected.isEmpty)
    XCTAssertFalse(model.running)
  }

  @MainActor
  func testUSBItemsAreSeparateFromUserAppsAndClearedOnDisconnect() async throws {
    let model = AppModel(readUSB: { _ in
      try InventoryReader.decode(
        Data(
          """
          {"appCount":4,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 1, count: 32).base64EncodedString())","apps":[
            {"bundleId":"com.apple.demo","applicationType":"User","keepById":true,"protected":true},
            {"bundleId":"example.helper","applicationType":"System","keepById":true,"protected":true},
            {"bundleId":"example.other","keepById":true,"protected":true},
            {"bundleId":"example.user","applicationType":"User","keepById":true,"protected":true}
          ]}
          """.utf8))
    })
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertEqual(model.apps.map(\.id), ["com.apple.demo", "example.user"])
    XCTAssertEqual(model.systemItems.map(\.id), ["example.helper", "example.other"])
    XCTAssertTrue((model.apps + model.systemItems).allSatisfy { $0.isProtected && !$0.canSelect })
    model.disconnect()
    XCTAssertTrue(model.systemItems.isEmpty)
  }

  @MainActor
  func testUSBRefreshProtectsRetainedAndNewAppsAndRejectsConflictingSnapshots() async throws {
    func snapshot(_ ids: [String]) throws -> Data {
      let rows: [[String: Any]] = ids.map {
        [
          "bundleId": $0, "applicationType": "User", "protected": true, "keepById": true,
          "version": "1.0", "build": "25",
        ]
      }
      return try JSONSerialization.data(withJSONObject: [
        "appCount": rows.count, "unmatchedKeeps": 0, "apps": rows,
        "usbTag": Data(repeating: 1, count: 32).base64EncodedString(),
      ])
    }
    let original = (0..<145).map { "example.test\($0)" }
    let updated = Array(original.dropFirst(6)) + ["example.new1", "example.new2"]
    let responses = try OSAllocatedUnfairLock<[(Data, Int32)]>(initialState: [
      (snapshot(original), 0), (snapshot(["example.test", "Example.Test"]), 0),
      (snapshot([]), 0), (snapshot(Array(original.prefix(10))), 20), (snapshot(updated), 0),
    ])
    let model = AppModel(readUSB: { _ in
      let (data, status) = try responses.withLock { queue in
        guard !queue.isEmpty else { throw ScanError.unavailable }
        return queue.removeFirst()
      }
      return try USBReader.decode(data, status: status, reason: .exit)
    })
    model.scanUSB()
    try await waitForCompletion(model)
    let before = model.apps
    let timestamp = model.lastScan
    XCTAssertNil(model.changes)
    XCTAssertEqual(before.map(\.id), original)
    model.toggleStorageReview(try XCTUnwrap(before.first))
    XCTAssertEqual(model.storageReviewIDs.count, 1)
    for issue in [ScanError.untrusted, .invalid, .usbInventory] {
      model.refresh()
      model.scanUSB()
      try await waitForCompletion(model)
      XCTAssertTrue(model.stale)
      model.toggleStorageReview(try XCTUnwrap(before.first))
      XCTAssertTrue(model.storageReviewIDs.isEmpty)
      XCTAssertNil(model.changes)
      XCTAssertEqual(model.error, issue.localizedDescription)
      XCTAssertEqual(model.apps, before)
      XCTAssertEqual(model.lastScan, timestamp)
      XCTAssertFalse(model.canReview)
    }
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertFalse(model.stale)
    XCTAssertNil(model.error)
    XCTAssertFalse(model.usageSkipped, "Refreshing is not an owner decision to skip usage.")
    let changes = try XCTUnwrap(model.changes)
    XCTAssertEqual(changes.unchanged.count, 139)
    XCTAssertEqual(changes.absent.map(\.id), Array(original.prefix(6)))
    XCTAssertEqual(changes.added.map(\.id), ["example.new1", "example.new2"])
    XCTAssertTrue(changes.updated.isEmpty && changes.unknown.isEmpty)
    XCTAssertTrue(model.apps.allSatisfy { $0.isProtected && !$0.canSelect })
    model.apps.forEach(model.toggle)
    XCTAssertTrue(model.selected.isEmpty)
    XCTAssertFalse(model.canReview)
    XCTAssertTrue(responses.withLock { $0.isEmpty })
  }

  @MainActor
  func testRefreshRejectsMissingOrDifferentTagsAndDisconnectRotatesSession() async throws {
    let requests = OSAllocatedUnfairLock(initialState: [Data]())
    let first = Data(repeating: 7, count: 32)
    let other = Data(repeating: 8, count: 32)
    let model = AppModel(readUSB: { request in
      let index = requests.withLock {
        $0.append(request)
        return $0.count - 1
      }
      let tag = [first, Data(), other, first, other][index]
      let json = """
        {"appCount":1,"unmatchedKeeps":0,"usbTag":"\(tag.base64EncodedString())",
         "phone":{"product":"iPhone17,1","name":"Same name","build":"99A123"},
         "apps":[{"bundleId":"example.test\(index)","applicationType":"User","keepById":true,"protected":true}]}
        """
      return try InventoryReader.decode(Data(json.utf8))
    })
    model.scanUSB()
    try await waitForCompletion(model)
    for issue in [ScanError.phoneMismatch, .differentPhone] {
      model.refresh()
      model.scanUSB()
      try await waitForCompletion(model)
      XCTAssertEqual(model.error, issue.localizedDescription)
      XCTAssertTrue(model.stale)
      XCTAssertEqual(model.apps.map(\.id), ["example.test0"])
      XCTAssertNil(model.changes)
    }
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertEqual(model.changes?.absent.first?.id, "example.test0")
    XCTAssertEqual(model.changes?.added.first?.id, "example.test3")
    model.switchPhone()
    XCTAssertFalse(model.busy, "Switching requires the explicit phone choice.")
    XCTAssertEqual(model.apps.map(\.id), ["example.test3"])
    model.refresh()
    model.switchPhone()
    XCTAssertNil(model.changes)
    try await waitForCompletion(model)
    XCTAssertEqual(model.apps.map(\.id), ["example.test4"])
    XCTAssertNil(model.changes)
    let sent = requests.withLock { $0 }
    XCTAssertEqual(sent.map(\.count), [65, 97, 97, 97, 65])
    XCTAssertEqual(sent.first?.first, 1)
    for request in sent.dropFirst().prefix(3) { XCTAssertTrue(request == sent[0] + first) }
    XCTAssertFalse(sent.first == sent.last)
  }

  func testComparisonKeepsExactCaseAndDistinguishesUnknownVersions() throws {
    func apps(_ versions: [(String, String?, String?)]) throws -> [PhoneApp] {
      let rows: [[String: Any]] = versions.map { id, version, build in
        var row: [String: Any] = [
          "bundleId": id, "protected": true, "keepById": true, "applicationType": "User",
        ]
        row["version"] = version
        row["build"] = build
        return row
      }
      let data = try JSONSerialization.data(withJSONObject: [
        "appCount": rows.count, "unmatchedKeeps": 0, "apps": rows,
      ])
      return try InventoryReader.decode(data).apps
    }
    let old = try apps([
      ("example.app", "1", "1"), ("example.game", "1", "2"), ("example.other", nil, "3"),
      ("example.Test", "2", "3"),
    ])
    let new = try apps([
      ("example.app", "2", "1"), ("example.game", "1", "5"), ("example.other", "2", "3"),
      ("example.test", "2", "3"),
    ])
    let changes = ScanChanges(previous: old, current: new)
    XCTAssertEqual(changes.updated.map(\.id), ["example.app", "example.game"])
    XCTAssertEqual(changes.unknown.map(\.id), ["example.other"])
    XCTAssertEqual(changes.added.map(\.id), ["example.test"])
    XCTAssertEqual(changes.absent.map(\.id), ["example.Test"])
    XCTAssertTrue(changes.unchanged.isEmpty)
  }

  @MainActor
  func testFailedSwitchDoesNotPresentThePreviousPhonesApps() async throws {
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let model = AppModel(readUSB: { _ in
      let count = reads.withLock {
        $0 += 1
        return $0
      }
      guard count == 1 else { throw ScanError.trust }
      let json = """
        {"appCount":1,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 1, count: 32).base64EncodedString())","apps":[
          {"bundleId":"example.first","applicationType":"User","keepById":true,"protected":true}
        ]}
        """
      return try InventoryReader.decode(Data(json.utf8))
    })
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertEqual(model.apps.count, 1)
    model.refresh()
    model.switchPhone()
    try await waitForCompletion(model)
    XCTAssertEqual(model.source, .none)
    XCTAssertEqual(model.page, .connect)
    XCTAssertEqual(model.error, ScanError.trust.localizedDescription)
    XCTAssertTrue(model.apps.isEmpty && model.systemItems.isEmpty)
    XCTAssertNil(model.activity)
    XCTAssertNil(model.changes)
  }

  @MainActor
  func testUSBRefreshRequiresNewDeviceChoice() async throws {
    let model = AppModel(readUSB: { _ in
      try InventoryReader.decode(
        Data(
          """
          {"appCount":1,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 1, count: 32).base64EncodedString())","apps":[{"bundleId":"example.usb","applicationType":"User","keepById":true,"protected":true}]}
          """.utf8))
    })
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertEqual(model.source, .usb)
    let scan = model.lastScan
    model.refresh()
    XCTAssertTrue(model.choosingDevice)
    XCTAssertFalse(model.busy)
    model.cancelDeviceChoice()
    model.scanUSB()
    XCTAssertFalse(model.busy)
    XCTAssertEqual(model.lastScan, scan)
    XCTAssertEqual(model.apps.first?.id, "example.usb")
    XCTAssertFalse(model.canReview)
    model.startUsage()
    model.cancelUsage()
    model.refresh()
    model.scanUSB()
    try await waitForCompletion(model)
    XCTAssertTrue(model.usageSkipped, "An explicit Not now survives the next scan.")
  }

  @MainActor
  func testInvalidDemoBackupBlocksEveryDispatch() async throws {
    let time = Date(timeIntervalSinceReferenceDate: 900_000_000)
    func backup(
      age: TimeInterval = 60, phone: String = Demo.phoneID, successful: Bool = true,
      encrypted: Bool = true, current: Bool = true
    ) -> DemoBackup {
      DemoBackup(
        phoneID: phone, completedAt: time.addingTimeInterval(-age),
        successful: successful, encrypted: encrypted, includesLatestChanges: current)
    }
    let invalid: [DemoBackup?] = [
      nil, backup(phone: "example.other-phone"), backup(successful: false),
      backup(encrypted: false), backup(current: false), backup(age: -1),
      backup(age: 86_400), backup(age: 86_401),
    ]
    for evidence in invalid {
      var sent = 0
      let model = AppModel(
        wallNow: { time },
        simulateStep: { step in
          sent += 1
          return step.observation(step.remaining)
        })
      model.loadDemo()
      model.demoBackup = evidence
      model.toggle(try XCTUnwrap(model.apps.first(where: \.canSelect)))
      model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
      try await waitForCompletion(model)
      XCTAssertEqual(sent, 0)
      XCTAssertNotNil(model.error)
      XCTAssertTrue(model.receipts.isEmpty && model.selected.isEmpty)
      XCTAssertEqual(model.apps, Demo.inventory.apps)
    }
  }

  @MainActor
  func testDemoBackupExpiresBetweenStepsWithoutRetry() async throws {
    var time = Date(timeIntervalSinceReferenceDate: 900_000_000)
    var sent = [String]()
    let model = AppModel(
      wallNow: { time },
      simulateStep: { step in
        sent.append(step.target.id)
        time.addTimeInterval(60)
        return step.observation(step.remaining)
      })
    model.loadDemo()
    model.demoBackup = DemoBackup(
      phoneID: Demo.phoneID, completedAt: time.addingTimeInterval(-86_340),
      successful: true, encrypted: true, includesLatestChanges: true)
    let targets = Array(model.apps.filter(\.canSelect).prefix(2))
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertEqual(sent, [targets[0].id])
    XCTAssertEqual(receipt.removed, [targets[0]])
    XCTAssertEqual(receipt.skipped, [targets[1]])
    XCTAssertNil(receipt.unverified)
    XCTAssertTrue(receipt.message.localizedCaseInsensitiveContains("backup"))
    XCTAssertEqual(model.apps, Demo.inventory.apps.filter { $0 != targets[0] })
  }

  @MainActor
  func testBackupCompletedAtReviewTimeIsValid() async throws {
    let time = Date(timeIntervalSinceReferenceDate: 900_000_000)
    let model = AppModel(
      wallNow: { time },
      simulateStep: { $0.observation($0.remaining) })
    model.loadDemo()
    model.demoBackup = DemoBackup(
      phoneID: Demo.phoneID, completedAt: time, successful: true, encrypted: true,
      includesLatestChanges: true)
    let target = try XCTUnwrap(model.apps.first(where: \.canSelect))
    model.toggle(target)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    XCTAssertEqual(model.receipts.first?.removed, [target])
    model.disconnect()
    XCTAssertNil(model.demoBackup)
  }

  @MainActor
  func testNewValidBackupCannotReplaceTheOneReviewed() async throws {
    let time = Date(timeIntervalSinceReferenceDate: 900_000_000)
    let model = AppModel(
      wallNow: { time },
      simulateStep: { _ in
        XCTFail("Changed evidence must not reach a simulated step")
        throw ScanError.untrusted
      })
    model.loadDemo()
    model.toggle(try XCTUnwrap(model.apps.first(where: \.canSelect)))
    let reviewed = try XCTUnwrap(model.demoReview)
    model.demoBackup = DemoBackup(
      phoneID: Demo.phoneID, completedAt: time, successful: true, encrypted: true,
      includesLatestChanges: true)
    XCTAssertNil(model.backupIssue(for: model.demoBackup))
    model.simulateRemoval(review: reviewed, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    XCTAssertTrue(model.selected.isEmpty && model.receipts.isEmpty)
    XCTAssertTrue(try XCTUnwrap(model.error).contains("changed"))
  }

  @MainActor
  func testOwnerCheckAppliesOnceToTheExactReview() async throws {
    var prompts = [Int]()
    var sent = [String]()
    let model = AppModel(
      checkOwner: { count in
        prompts.append(count)
        return .verified
      },
      simulateStep: { step in
        sent.append(step.target.id)
        return step.observation(step.remaining)
      })
    model.loadDemo()
    let choices = model.apps.filter(\.canSelect)
    let first = try XCTUnwrap(choices.first)
    model.toggle(first)
    let review = try XCTUnwrap(model.demoReview)
    for verify in [true, true, false] {
      model.simulateRemoval(review: review, loss: true, recovered: [first.id], verifyOwner: verify)
    }
    XCTAssertTrue(model.checkingOwner)
    XCTAssertFalse(model.running)
    XCTAssertNil(model.journal.checkpoint)
    XCTAssertTrue(sent.isEmpty)
    try await waitForCompletion(model)
    XCTAssertEqual(prompts, [1])
    XCTAssertEqual(sent, [first.id])
    XCTAssertEqual(model.receipts.map(\.id), [review.id])

    let next = try XCTUnwrap(model.apps.first(where: \.canSelect))
    model.toggle(next)
    model.simulateRemoval(review: review, loss: true, recovered: [next.id], verifyOwner: true)
    XCTAssertFalse(model.checkingOwner)
    XCTAssertTrue(model.selected.isEmpty)
    model.toggle(next)
    model.simulateRemoval(
      review: model.demoReview, loss: true, recovered: model.selected, verifyOwner: true)
    try await waitForCompletion(model)
    XCTAssertEqual(prompts, [1, 1])
    XCTAssertEqual(sent, [first.id, next.id])
    XCTAssertEqual(model.receipts.count, 2)
  }

  @MainActor
  func testFailedOwnerCheckCannotFallBackToSimulation() async throws {
    for result in [OwnerCheck.denied, .cancelled, .unavailable] {
      var prompts = 0
      let model = AppModel(
        checkOwner: { _ in
          prompts += 1
          return result
        },
        simulateStep: { _ in
          XCTFail("Failed verification cannot dispatch")
          throw ScanError.untrusted
        })
      model.loadDemo()
      model.toggle(try XCTUnwrap(model.apps.first(where: \.canSelect)))
      model.simulateRemoval(
        review: model.demoReview, loss: true, recovered: model.selected, verifyOwner: true)
      try await waitForCompletion(model)
      XCTAssertEqual(prompts, 1)
      XCTAssertNotNil(model.error)
      XCTAssertNil(model.journal.checkpoint)
      XCTAssertTrue(model.receipts.isEmpty && model.selected.isEmpty)
      XCTAssertEqual(model.apps, Demo.inventory.apps)
    }
  }

  @MainActor
  func testLateOwnerSuccessCannotDispatchOrReplaceANewerReview() async throws {
    for change in [
      "dismiss", "reselect", "backup", "refresh", "disconnect", "expiry", "backup age",
    ] {
      var instant = ContinuousClock.now
      var wall = Date()
      var reply: CheckedContinuation<OwnerCheck, Never>?
      let prompted = expectation(description: change)
      let answered = expectation(description: "Answered \(change)")
      let model = AppModel(
        now: { instant }, wallNow: { wall },
        checkOwner: { _ in
          let result = await withCheckedContinuation { continuation in
            reply = continuation
            prompted.fulfill()
          }
          answered.fulfill()
          return result
        },
        simulateStep: { _ in
          XCTFail("Late owner response after \(change)")
          throw ScanError.untrusted
        })
      model.loadDemo()
      let target = try XCTUnwrap(model.apps.first(where: \.canSelect))
      model.toggle(target)
      model.simulateRemoval(
        review: model.demoReview, loss: true, recovered: model.selected, verifyOwner: true)
      await fulfillment(of: [prompted], timeout: 2)
      XCTAssertTrue(model.checkingOwner)
      XCTAssertNil(model.journal.checkpoint)
      switch change {
      case "dismiss": model.cancelOwnerCheck()
      case "reselect":
        model.cancelReview()
        model.toggle(target)
      case "backup":
        let original = model.demoBackup
        model.demoBackup = nil
        model.demoBackup = original
      case "refresh": model.refresh()
      case "disconnect": model.disconnect()
      case "expiry": instant = instant.advanced(by: .seconds(1800))
      case "backup age": wall = wall.addingTimeInterval(23 * 3600)
      default: XCTFail("Missing scenario")
      }
      let selection = model.selected
      try XCTUnwrap(reply).resume(returning: .verified)
      await fulfillment(of: [answered], timeout: 2)
      try await waitForCompletion(model)
      XCTAssertNil(model.journal.checkpoint, change)
      XCTAssertTrue(model.receipts.isEmpty, change)
      if change == "expiry" || change == "backup age" {
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertNotNil(model.error)
      } else {
        XCTAssertEqual(model.selected, selection, change)
        XCTAssertNil(model.error, change)
      }
    }
  }

  @MainActor
  func testExactApprovalAndProtection() async throws {
    let model = AppModel()
    model.loadDemo()
    XCTAssertFalse(model.canReview)
    for row in model.apps where !row.canSelect { model.toggle(row) }
    XCTAssertTrue(model.selected.isEmpty)
    let choices = model.apps.filter(\.canSelect)
    XCTAssertGreaterThanOrEqual(choices.count, 2)
    let a = choices[0]
    let b = choices[1]
    model.toggle(a)
    model.toggle(b)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: [a.id])
    XCTAssertFalse(model.running)
    XCTAssertTrue(model.selected.isEmpty)
    XCTAssertNotNil(model.error)
    model.toggle(a)
    model.simulateRemoval(review: nil, loss: true, recovered: [a.id])
    XCTAssertFalse(model.running)
    model.toggle(a)
    model.simulateRemoval(review: model.demoReview, loss: false, recovered: [a.id])
    XCTAssertFalse(model.running)
    XCTAssertTrue(model.receipts.isEmpty)
    XCTAssertEqual(model.apps, Demo.inventory.apps)
    model.toggle(a)
    model.toggle(b)
    model.keep(a)
    model.toggle(a)
    XCTAssertTrue(model.selected.isEmpty)
    model.refresh()
    XCTAssertTrue(try XCTUnwrap(model.apps.first { $0.id == a.id }).isProtected)
    model.toggle(b)
    model.refresh()
    XCTAssertFalse(model.canReview)
  }

  @MainActor
  func testReviewIncludesHiddenSelectionsAndCancellationInvalidatesThem() throws {
    let model = AppModel()
    model.loadDemo()
    let targets = Array(model.apps.filter(\.canSelect).prefix(2))
    targets.forEach(model.toggle)
    var filters = AppFilters()
    filters.query = targets[0].name
    let visible = model.apps.filter(filters.matches)
    XCTAssertEqual(visible, [targets[0]])
    XCTAssertEqual(model.selectedApps, targets)
    let old = model.selected
    model.cancelReview()
    XCTAssertFalse(model.canReview)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: old)
    XCTAssertFalse(model.running)
    XCTAssertTrue(model.receipts.isEmpty)
    XCTAssertEqual(model.apps, Demo.inventory.apps)
  }

  @MainActor
  func testStaleDemoReviewCannotBeReusedForAnIdenticalSelection() throws {
    let model = AppModel()
    model.loadDemo()
    let target = try XCTUnwrap(model.apps.first(where: \.canSelect))
    model.toggle(target)
    let original = try XCTUnwrap(model.demoReview)
    model.cancelReview()
    model.toggle(target)
    model.simulateRemoval(review: original, loss: true, recovered: [target.id])
    XCTAssertFalse(model.running)
    XCTAssertNil(model.journal.checkpoint)
    XCTAssertTrue(model.receipts.isEmpty && model.selected.isEmpty)
    XCTAssertNotNil(model.error)
  }

  @MainActor
  func testDriftInPhoneScanOrTargetBlocksDispatch() async throws {
    let model = AppModel(simulateStep: { _ in
      XCTFail("A changed review must not dispatch")
      throw ScanError.untrusted
    })
    model.loadDemo()
    let target = try XCTUnwrap(model.apps.first(where: \.canSelect))
    for change in ["phone", "scan", "version", "build", "size", "decision", "unselected"] {
      model.toggle(target)
      let current = try XCTUnwrap(model.demoReview)
      let row = PhoneApp(
        id: target.id, name: target.name, version: change == "version" ? "999" : target.version,
        build: change == "build" ? "999" : target.build,
        appBytes: change == "size" ? 1 : target.appBytes, dataBytes: target.dataBytes,
        activeDays: target.activeDays, daysAgo: target.daysAgo, category: target.category,
        decision: change == "decision" ? .protected : target.decision,
        reason: target.reason, symbol: target.symbol, removable: target.removable, isDemo: true,
        demoEligibility: target.demoEligibility)
      var inventory = current.inventory
      if change == "unselected" { inventory.removeAll { $0.id != target.id } }
      let changed = DemoReview(
        id: current.id, phoneID: change == "phone" ? "other" : current.phoneID,
        device: current.device, apps: [row], inventory: inventory,
        scan: change == "scan" ? current.scan.addingTimeInterval(-1) : current.scan,
        backup: current.backup)
      model.simulateRemoval(review: changed, loss: true, recovered: [target.id])
      try await waitForCompletion(model)
      XCTAssertTrue(model.receipts.isEmpty && model.selected.isEmpty, change)
      XCTAssertNil(model.journal.checkpoint, change)
    }
  }

  @MainActor
  func testAuditFailureBeforeIntentOrAfterDispatchNeverAdvancesInventory() async throws {
    for failOnIntent in [true, false] {
      var dispatched = [String]()
      let store = DemoJournal { checkpoint in
        if (checkpoint.phase == .pending) == failOnIntent { throw CocoaError(.fileWriteOutOfSpace) }
      }
      let model = AppModel(
        journal: store,
        simulateStep: { step in
          dispatched.append(step.target.id)
          return step.observation(step.remaining)
        })
      model.loadDemo()
      let targets = model.apps.filter(\.canSelect)
      targets.forEach(model.toggle)
      model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
      try await waitForCompletion(model)
      XCTAssertEqual(dispatched, failOnIntent ? [] : [targets[0].id])
      let receipt = try XCTUnwrap(model.receipts.first)
      XCTAssertTrue(receipt.removed.isEmpty)
      XCTAssertEqual(receipt.unverified, failOnIntent ? nil : targets[0])
      XCTAssertEqual(receipt.skipped, failOnIntent ? targets : Array(targets.dropFirst()))
      XCTAssertEqual(receipt.before, receipt.after)
      XCTAssertFalse(receipt.verified)
      XCTAssertEqual(model.apps, Demo.inventory.apps)
      XCTAssertNil(model.journal.checkpoint)
    }
  }

  @MainActor
  func testWorkerInterruptionReconcilesOnceFromLastCheckpoint() async throws {
    var durable: DemoCheckpoint?
    var dispatched = [String]()
    let journal = DemoJournal { durable = $0 }
    let model = AppModel(
      journal: journal,
      simulateStep: { step in
        XCTAssertEqual(durable?.phase, .pending)
        dispatched.append(step.target.id)
        if dispatched.count == 2 { throw CancellationError() }
        return step.observation(step.remaining)
      })
    model.loadDemo()
    let targets = model.apps.filter(\.canSelect)
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    let interrupted = try XCTUnwrap(durable)
    var reconstructed = DemoJournal()
    reconstructed.reconcile(interrupted, message: "Interrupted")
    reconstructed.reconcile(interrupted, message: "Duplicate")
    XCTAssertEqual(reconstructed.receipts.count, 1)
    let receipt = try XCTUnwrap(reconstructed.receipts.first)
    XCTAssertEqual(receipt.id, model.receipts.first?.id)
    XCTAssertEqual(receipt.removed, [targets[0]])
    XCTAssertEqual(receipt.unverified, targets[1])
    XCTAssertEqual(receipt.skipped, Array(targets.dropFirst(2)))
    XCTAssertEqual(receipt.before - receipt.after, 1)
    XCTAssertEqual(dispatched, targets.prefix(2).map(\.id))
    XCTAssertNil(reconstructed.checkpoint)
  }

  @MainActor
  func testAbruptWorkerExitAroundVerificationWrite() async throws {
    struct Snapshot: Codable {
      let id: UUID
      let before: Int
      let targets: [String]
      let verified: Int
      let phase: String
    }

    let selector = "AppSnipTests.WorkflowTests/testAbruptWorkerExitAroundVerificationWrite"
    let mode = "APPSNIP_TEST_WORKER_EXIT"
    let exitStatus: Int32 = 73
    if let boundary = ProcessInfo.processInfo.environment[mode] {
      guard CommandLine.arguments.contains(selector), ["before", "after"].contains(boundary)
      else { return XCTFail("Unexpected worker invocation") }
      let journal = DemoJournal { record in
        let secondResult = record.verifiedCount == 2 && record.phase == .ready
        if secondResult && boundary == "before" { _exit(exitStatus) }
        let snapshot = Snapshot(
          id: record.id, before: record.before, targets: record.targets.map(\.id),
          verified: record.verifiedCount, phase: record.phase.rawValue)
        let bytes = try JSONEncoder().encode(snapshot)
        try FileHandle.standardOutput.write(
          contentsOf: Data("checkpoint:".utf8) + bytes + Data([10]))
        if secondResult { _exit(exitStatus) }
      }
      let model = AppModel(
        journal: journal,
        simulateStep: { step in
          try FileHandle.standardOutput.write(contentsOf: Data("dispatch:\(step.target.id)\n".utf8))
          return step.observation(step.remaining)
        })
      model.loadDemo()
      model.apps.filter(\.canSelect).forEach(model.toggle)
      model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
      try await waitForCompletion(model)
      return XCTFail("Worker did not reach the second verification")
    }

    let targets = Demo.inventory.apps.filter(\.canSelect)
    guard targets.count >= 3 else { return XCTFail("Need verified, pending and skipped fixtures") }
    for boundary in ["before", "after"] {
      let worker = Process()
      worker.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
      worker.arguments = ["xctest", "-XCTest", selector, Bundle(for: Self.self).bundlePath]
      var environment = ProcessInfo.processInfo.environment
      environment[mode] = boundary
      worker.environment = environment
      let output = Pipe()
      worker.standardOutput = output
      try worker.run()
      let bytes = try XCTUnwrap(output.fileHandleForReading.readToEnd())
      worker.waitUntilExit()
      XCTAssertEqual(worker.terminationReason, .exit)
      XCTAssertEqual(worker.terminationStatus, exitStatus)
      let lines = String(decoding: bytes, as: UTF8.self).split(separator: "\n")
      XCTAssertEqual(
        lines.filter { $0.hasPrefix("dispatch:") }.map(String.init),
        targets.prefix(2).map { "dispatch:\($0.id)" })
      let line = try XCTUnwrap(lines.last { $0.hasPrefix("checkpoint:") })
      let saved = try JSONDecoder().decode(
        Snapshot.self, from: Data(line.dropFirst("checkpoint:".count).utf8))
      XCTAssertEqual(saved.targets, targets.map(\.id))
      XCTAssertEqual(saved.before, Demo.inventory.apps.count)
      let record = DemoCheckpoint(
        id: saved.id, before: saved.before, targets: targets,
        verifiedCount: saved.verified,
        phase: try XCTUnwrap(DemoCheckpoint.Phase(rawValue: saved.phase)))
      var journal = DemoJournal()
      journal.reconcile(record, message: "Worker exited")
      journal.reconcile(record, message: "Duplicate")
      XCTAssertNil(journal.checkpoint)
      XCTAssertEqual(journal.receipts.count, 1)
      let receipt = try XCTUnwrap(journal.receipts.first)
      XCTAssertEqual(receipt.removed, Array(targets.prefix(boundary == "before" ? 1 : 2)))
      XCTAssertEqual(receipt.unverified, boundary == "before" ? targets[1] : nil)
      XCTAssertEqual(receipt.skipped, Array(targets.dropFirst(2)))
    }
  }

  @MainActor
  func testExpiryBlocksDispatchAndStopsRemainingWorkAfterAnInFlightStep() async throws {
    var time = ContinuousClock.now
    var sent = [String]()
    let model = AppModel(
      now: { time },
      simulateStep: { step in
        sent.append(step.target.id)
        time = time.advanced(by: .seconds(1800))
        return step.observation(step.remaining)
      })
    model.loadDemo()
    let targets = model.apps.filter(\.canSelect)
    targets.forEach(model.toggle)
    time = time.advanced(by: .seconds(1800))
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    XCTAssertTrue(sent.isEmpty && model.selected.isEmpty && model.receipts.isEmpty)
    XCTAssertFalse(model.running)
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertEqual(sent, [targets[0].id])
    XCTAssertEqual(receipt.removed, [targets[0]])
    XCTAssertNil(receipt.unverified)
    XCTAssertEqual(receipt.skipped, Array(targets.dropFirst()))
    XCTAssertFalse(receipt.verified)
  }

  @MainActor
  func testConfirmedRefusalStopsWithoutCountingTheTargetOrRetrying() async throws {
    for count in [2, 3] {
      var sent = [String]()
      let model = AppModel(simulateStep: { step in
        sent.append(step.target.id)
        if sent.count == 1 { return step.observation(step.remaining) }
        return step.observation(Array(step.inventory.reversed()), reply: .refused)
      })
      model.loadDemo()
      let targets = Array(model.apps.filter(\.canSelect).prefix(count))
      targets.forEach(model.toggle)
      model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
      try await waitForCompletion(model)
      let receipt = try XCTUnwrap(model.receipts.first)
      XCTAssertEqual(sent, targets.prefix(2).map(\.id))
      XCTAssertFalse(receipt.verified)
      XCTAssertEqual(receipt.removed, [targets[0]])
      XCTAssertEqual(receipt.refused, targets[1])
      XCTAssertNil(receipt.unverified)
      XCTAssertEqual(receipt.skipped, Array(targets.dropFirst(2)))
      XCTAssertEqual(receipt.before - receipt.after, 1)
      XCTAssertEqual(model.apps, Demo.inventory.apps.filter { $0 != targets[0] })
    }
  }

  @MainActor
  func testUnrecordedRefusalRemainsUnknown() async throws {
    var checkpoints = [DemoCheckpoint]()
    let model = AppModel(
      journal: DemoJournal { record in
        if record.phase == .refused { throw CocoaError(.fileWriteOutOfSpace) }
        checkpoints.append(record)
      },
      simulateStep: { $0.observation($0.inventory, reply: .refused) })
    model.loadDemo()
    let targets = model.apps.filter(\.canSelect)
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    XCTAssertEqual(checkpoints.map(\.phase), [.pending])
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertNil(receipt.refused)
    XCTAssertEqual(receipt.unverified, targets.first)
    XCTAssertEqual(receipt.before, receipt.after)
    XCTAssertEqual(receipt.skipped, Array(targets.dropFirst()))
  }

  @MainActor
  func testRefusalWithMissingTargetCannotCountAsRemoval() async throws {
    let model = AppModel(simulateStep: { $0.observation($0.remaining, reply: .refused) })
    model.loadDemo()
    let targets = model.apps.filter(\.canSelect)
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertTrue(receipt.removed.isEmpty)
    XCTAssertNil(receipt.refused)
    XCTAssertEqual(receipt.unverified, targets.first)
    XCTAssertEqual(receipt.skipped, Array(targets.dropFirst()))
    XCTAssertEqual(model.apps, Demo.inventory.apps)
  }

  @MainActor
  func testInterruptedOrConflictingStepIsUnknownAndNeverRetried() async throws {
    for failure in [ScanError.timeout, .noPhone, .trust, .phoneMismatch] {
      var sent = [String]()
      let model = AppModel(simulateStep: { step in
        sent.append(step.target.id)
        if sent.count == 1 { return step.observation(step.remaining) }
        if failure == .phoneMismatch { return step.observation([]) }
        throw failure
      })
      model.loadDemo()
      let targets = model.apps.filter(\.canSelect)
      targets.forEach(model.toggle)
      let selection = model.selected
      let review = model.demoReview
      model.simulateRemoval(review: review, loss: true, recovered: selection)
      model.simulateRemoval(review: review, loss: true, recovered: selection)
      try await waitForCompletion(model)
      XCTAssertEqual(sent, Array(targets.prefix(2)).map(\.id))
      XCTAssertEqual(model.receipts.count, 1)
      let receipt = try XCTUnwrap(model.receipts.first)
      XCTAssertFalse(receipt.verified)
      XCTAssertEqual(receipt.removed, [targets[0]])
      XCTAssertEqual(receipt.unverified, targets[1])
      XCTAssertEqual(receipt.skipped, Array(targets.dropFirst(2)))
      XCTAssertEqual(receipt.before - receipt.after, 1)
      XCTAssertEqual(model.apps, Demo.inventory.apps.filter { $0 != targets[0] })
      XCTAssertNil(model.inFlight)
      model.toggle(targets[1])
      model.toggle(targets[2])
      XCTAssertTrue(
        model.selected.isEmpty, "An unknown result needs a fresh read before another review.")
      model.refresh()
      XCTAssertEqual(model.page, .history)
      XCTAssertFalse(model.canReview)
    }
  }

  @MainActor
  func testLostReplyRechecksPhoneWithoutCreditingOrResuming() async throws {
    let model = AppModel()
    model.loadDemo()
    let targets = model.apps.filter(\.canSelect)
    let kept = try XCTUnwrap(targets.last)
    model.keep(kept)
    let before = model.apps
    let plan = Array(targets.dropLast())
    plan.forEach(model.toggle)
    let approval = try XCTUnwrap(model.demoReview)
    model.simulateRemoval(
      review: approval, loss: true, recovered: model.selected, loseFirstReply: true)
    try await waitForCompletion(model)
    let original = try XCTUnwrap(model.receipts.first)
    XCTAssertEqual(original.unverified, plan[0])
    XCTAssertEqual(original.skipped, Array(plan.dropFirst()))
    XCTAssertTrue(original.removed.isEmpty)
    XCTAssertEqual(model.apps, before)
    XCTAssertTrue(model.needsDemoRecheck)
    model.recheckDemo(receiptID: original.id)
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertEqual(receipt.recheck, .notListed)
    XCTAssertEqual(receipt.id, original.id)
    XCTAssertEqual(receipt.date, original.date)
    XCTAssertEqual(receipt.after, original.before)
    XCTAssertFalse(receipt.verified)
    XCTAssertTrue(receipt.removed.isEmpty)
    XCTAssertEqual(receipt.unverified, original.unverified)
    XCTAssertEqual(receipt.skipped, original.skipped)
    XCTAssertEqual(model.apps, before.filter { $0 != plan[0] })
    XCTAssertFalse(model.needsDemoRecheck || model.running || model.canReview)
    XCTAssertTrue(model.selected.isEmpty)
    model.toggle(plan[1])
    XCTAssertNotEqual(model.demoReview?.id, approval.id)
    model.simulateRemoval(review: approval, loss: true, recovered: model.selected)
    XCTAssertFalse(model.running)
    XCTAssertEqual(model.receipts.count, 1)
    XCTAssertTrue(model.selected.isEmpty)
    model.error = nil
    model.toggle(plan[1])
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    XCTAssertEqual(model.receipts.count, 2)
    XCTAssertEqual(model.receipts.first?.removed, [plan[1]])
    XCTAssertEqual(model.receipts.last?.recheck, .notListed)
    XCTAssertEqual(model.receipts.last?.unverified, plan[0])
    XCTAssertEqual(model.receipts.last?.after, original.after)
  }

  @MainActor
  func testRecheckRejectsStaleOrConflictingEvidenceAndOnlyReadsOnceOnSuccess() async throws {
    let before = Demo.inventory.apps
    var response: DemoListing?
    var reads = 0
    var dispatches = 0
    let model = AppModel(
      readDemo: {
        reads += 1
        guard let response else { throw ScanError.timeout }
        return response
      },
      simulateStep: { _ in
        dispatches += 1
        throw ScanError.noPhone
      })
    model.loadDemo()
    let target = try XCTUnwrap(before.first(where: \.canSelect))
    model.toggle(target)
    let review = try XCTUnwrap(model.demoReview)
    model.simulateRemoval(review: review, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    let id = try XCTUnwrap(model.receipts.first?.id)
    model.recheckDemo(receiptID: UUID())
    XCTAssertEqual(reads, 0)
    var changed = before
    changed[1].alwaysKept = true
    var duplicate = before
    duplicate[2] = duplicate[1]
    for candidate: DemoListing? in [
      nil,
      DemoListing(phoneID: "other", complete: true, apps: before),
      DemoListing(phoneID: Demo.phoneID, complete: false, apps: before),
      DemoListing(phoneID: Demo.phoneID, complete: true, apps: changed),
      DemoListing(phoneID: Demo.phoneID, complete: true, apps: duplicate),
      DemoListing(phoneID: Demo.phoneID, complete: true, apps: Array(before.dropLast())),
    ] {
      response = candidate
      model.error = nil
      model.recheckDemo(receiptID: id)
      XCTAssertNotNil(model.error)
      XCTAssertEqual(model.apps, before)
      XCTAssertTrue(model.needsDemoRecheck)
      XCTAssertNil(model.receipts.first?.recheck)
      model.toggle(target)
      XCTAssertTrue(model.selected.isEmpty)
    }
    response = DemoListing(phoneID: Demo.phoneID, complete: true, apps: Array(before.reversed()))
    model.recheckDemo(receiptID: id)
    XCTAssertNil(model.error)
    XCTAssertEqual(model.receipts.first?.recheck, .listed)
    XCTAssertEqual(model.apps, before)
    XCTAssertFalse(model.needsDemoRecheck)
    XCTAssertEqual(reads, 7)
    model.recheckDemo(receiptID: id)
    model.toggle(target)
    let fresh = try XCTUnwrap(model.demoReview)
    XCTAssertNotEqual(fresh.id, review.id)
    model.simulateRemoval(review: review, loss: true, recovered: model.selected)
    XCTAssertFalse(model.running)
    XCTAssertEqual(dispatches, 1)
    model.disconnect()
    model.recheckDemo(receiptID: id)
    XCTAssertTrue(model.receipts.isEmpty)
    XCTAssertEqual(reads, 7)
  }

  @MainActor
  func testSerialStopBeforeNextRequestAndClearOnDisconnect() async throws {
    let model = AppModel()
    model.loadDemo()
    let targets = Array(model.apps.filter(\.canSelect).prefix(2))
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    XCTAssertTrue(model.running)
    XCTAssertTrue(model.selected.isEmpty)
    model.disconnect()
    XCTAssertEqual(model.source, .demo)
    for _ in 0..<50 where model.inFlight == nil {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(model.inFlight, targets[0].id)
    model.stop()
    try await waitForCompletion(model)
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertEqual(receipt.removed, [targets[0]])
    XCTAssertEqual(receipt.skipped, [targets[1]])
    XCTAssertEqual(receipt.before - receipt.after, 1)
    XCTAssertEqual(model.apps, Demo.inventory.apps.filter { $0 != targets[0] })
    model.disconnect()
    XCTAssertEqual(model.source, .none)
    XCTAssertTrue(model.apps.isEmpty && model.receipts.isEmpty)
  }

  @MainActor
  func testUnverifiedObservationStopsAtLastVerifiedInventory() async throws {
    for failure in [
      DemoStep.VerificationFailure.wrongPhone, .wrongStep, .incomplete, .stillPresent, .changed,
    ] {
      var sent = [String]()
      let model = AppModel(simulateStep: { step in
        sent.append(step.target.id)
        if sent.count == 1 { return step.observation(step.remaining) }
        var result = step.remaining
        if failure == .stillPresent { result = step.inventory }
        if failure == .changed { result[0].alwaysKept = true }
        return DemoObservation(
          stepID: failure == .wrongStep ? UUID() : step.id,
          phoneID: failure == .wrongPhone ? "example.other" : step.phoneID,
          reply: .completed, complete: failure != .incomplete, apps: result)
      })
      model.loadDemo()
      let targets = model.apps.filter(\.canSelect)
      targets.forEach(model.toggle)
      model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
      try await waitForCompletion(model)
      let receipt = try XCTUnwrap(model.receipts.first)
      XCTAssertEqual(sent, targets.prefix(2).map(\.id))
      XCTAssertEqual(receipt.removed, [targets[0]])
      XCTAssertEqual(receipt.unverified, targets[1])
      XCTAssertEqual(receipt.skipped, Array(targets.dropFirst(2)))
      XCTAssertTrue(receipt.message.contains(failure.rawValue))
      XCTAssertEqual(model.apps, Demo.inventory.apps.filter { $0 != targets[0] })
    }
  }

  func testDuplicateOrMissingUnrelatedRecordCannotVerifyRemoval() throws {
    let inventory = Demo.inventory.apps
    let target = try XCTUnwrap(inventory.first(where: \.canSelect))
    let step = DemoStep(phoneID: Demo.phoneID, target: target, inventory: inventory)
    var duplicate = step.remaining
    duplicate[0] = duplicate[1]
    for rows in [
      duplicate, Array(step.remaining.dropFirst()), step.remaining + [step.remaining[0]],
    ] {
      XCTAssertEqual(step.verify(step.observation(rows)), .failure(.changed))
    }
  }

  func testRefusalRequiresCorrelatedCompleteUnchangedInventory() throws {
    let inventory = Demo.inventory.apps
    let target = try XCTUnwrap(inventory.first(where: \.canSelect))
    let step = DemoStep(phoneID: Demo.phoneID, target: target, inventory: inventory)
    for failure in [
      DemoStep.VerificationFailure.wrongStep, .wrongPhone, .incomplete, .conflictingRefusal,
    ] {
      var rows = inventory
      if failure == .conflictingRefusal { rows[1].alwaysKept = true }
      let observation = DemoObservation(
        stepID: failure == .wrongStep ? UUID() : step.id,
        phoneID: failure == .wrongPhone ? "example.other" : step.phoneID,
        reply: .refused, complete: failure != .incomplete, apps: rows)
      XCTAssertEqual(step.verify(observation), .failure(failure))
    }
  }

  @MainActor
  func testReorderedCompleteResultsPreserveInventoryOrder() async throws {
    let model = AppModel(simulateStep: { step in
      step.observation(Array(step.remaining.reversed()))
    })
    model.loadDemo()
    let targets = Array(model.apps.filter(\.canSelect).prefix(2))
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    try await waitForCompletion(model)
    XCTAssertEqual(model.receipts.first?.verified, true)
    XCTAssertEqual(model.receipts.first?.removed.map(\.id), targets.map(\.id))
    XCTAssertEqual(
      model.apps.map(\.id), Demo.inventory.apps.filter { !targets.contains($0) }.map(\.id))
  }

  @MainActor
  func testFullRunNeverTakesProtectedApps() async throws {
    let model = AppModel(checkOwner: { _ in
      XCTFail("The default demo must not prompt")
      return .denied
    })
    model.loadDemo()
    model.apps.forEach(model.toggle)
    let selected = model.selected
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: selected)
    try await waitForCompletion(model)
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertEqual(Set(receipt.removed.map(\.id)), selected)
    XCTAssertTrue(receipt.skipped.isEmpty)
    XCTAssertEqual(model.apps, Demo.inventory.apps.filter { !$0.canSelect })
    XCTAssertEqual(model.page, .history)
  }

  @MainActor
  private func waitForCompletion(_ model: AppModel) async throws {
    for _ in 0..<300 {
      if !model.running && !model.busy && !model.checkingOwner { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for the local workflow")
  }

  func testFiltersCombineWithoutInferringInactivity() {
    let apps = Demo.inventory.apps
    var filters = AppFilters()
    filters.activity = .unknown
    filters.storage = .large
    filters.policy = .reviewable
    filters.category = "Game"
    let matches = apps.filter(filters.matches).sorted(by: filters.ordered)
    XCTAssertEqual(matches.map(\.name), ["Summit Run", "Pocket Arcade"])
    filters.query = "  arcade "
    XCTAssertEqual(apps.filter(filters.matches).count, 1)
    filters.activity = .active
    XCTAssertTrue(apps.filter(filters.matches).isEmpty)
  }
}
