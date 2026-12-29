import AppKit
import SwiftUI
import XCTest
import os

@testable import AppSnip

final class RemovalTests: XCTestCase {
  private final class MemoryStore: RemovalStore {
    var records = [RemovalRecord]()
    var failRead = false
    var failWrite = false
    func load() throws -> [RemovalRecord] {
      if failRead { throw CocoaError(.fileReadCorruptFile) }
      return records
    }
    func save(_ records: [RemovalRecord]) throws {
      if failWrite { throw CocoaError(.fileWriteOutOfSpace) }
      self.records = records
    }
  }

  private let deleted = """
    {"reply":"completed","listed":false,"othersUnchanged":true,"inventoryTag":"\(Data(repeating: 9, count: 32).base64EncodedString())","availableBefore":1000000000,"availableAfter":2700000000}
    """

  private func output(_ text: String, status: Int32 = 0, killed: Bool = false) -> HelperTool.Output
  {
    HelperTool.Output(
      bytes: Data(text.utf8), status: status, reason: killed ? .uncaughtSignal : .exit)
  }

  @MainActor
  private func settle(_ model: AppModel) async throws {
    for _ in 0..<300 {
      if !model.busy && !model.checkingOwner { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out")
  }

  private static let names = [
    "Pocket Trails", "Tiny Racer", "Coupon Box", "Star Map", "Old Podcasts", "Photo Lab",
    "Quiz Night", "Recipe Jar", "City Bikes", "Paint Pad",
  ]

  private static func id(_ name: String) -> String {
    "example." + name.lowercased().replacingOccurrences(of: " ", with: "-")
  }

  private static func phone(_ names: [String]) throws -> Inventory {
    var rows = [[String: Any]]()
    for (index, name) in (names + ["Half App"]).enumerated() {
      var row: [String: Any] = [
        "bundleId": id(name), "name": name, "version": "2.\(index)",
        "applicationType": "User", "keepById": true, "protected": true,
        "unverifiedStorage": [
          "staticDiskUsage": 900_000_000 - index * 50_000_000,
          "dynamicDiskUsage": index == 0 ? 1_600_000_000 : 40_000_000,
        ],
      ]
      if name != "Half App" { row["build"] = "1" }
      if name.hasSuffix("Bank") { row["reason"] = "Sensitive category signal" }
      if name.hasSuffix("VPN") { row["reason"] = "VPN keyword" }
      rows.append(row)
    }
    return try InventoryReader.decode(
      try JSONSerialization.data(withJSONObject: [
        "appCount": rows.count, "unmatchedKeeps": 0, "apps": rows,
        "usbTag": Data(repeating: 3, count: 32).base64EncodedString(),
        "inventoryTag": Data(repeating: 5, count: 32).base64EncodedString(),
        "phone": ["product": "iPhone17,1", "name": "Test phone", "osVersion": "27.3"],
      ]))
  }

  // Scans a fictional phone and adds every reviewable app, including one with missing details that can't be deleted.
  @MainActor
  private func ready(
    _ store: MemoryStore, _ names: [String] = Array(names.prefix(3)),
    now: @escaping () -> ContinuousClock.Instant = { .now },
    authorize: @escaping @MainActor (String) async -> OwnerCheck = { _ in .verified },
    read: (@Sendable (Data) throws -> Inventory)? = nil,
    remove: @escaping @Sendable (Data) -> RemovalResult
  ) async throws -> AppModel {
    let model = AppModel(
      readUSB: read ?? { _ in try Self.phone(names) }, now: now, removalStore: store,
      authorizeRemoval: authorize, removeApp: remove)
    model.scanUSB()
    try await settle(model)
    XCTAssertFalse(model.canRemove, "Nothing is chosen yet.")
    for app in model.apps { model.toggleStorageReview(app) }
    return model
  }

  @MainActor
  private func approve(_ model: AppModel) throws {
    model.planRemoval()
    model.confirmRemoval(try XCTUnwrap(model.removalPlan), checks: agreed)
  }

  private func target(_ request: Data) -> String { String(decoding: request[97...], as: UTF8.self) }

  private let agreed = RemovalChecks(personal: true, backedUp: true, savedData: true)

  @MainActor
  func testOneApprovalDeletesTheListOneAppAtATime() async throws {
    let store = MemoryStore()
    let sent = OSAllocatedUnfairLock(initialState: [Data]())
    let reasons = OSAllocatedUnfairLock(initialState: [String]())
    // Each reply carries a different list tag: 1, then 2, then 3.
    let replies = (1...3).map { index in
      let tag = Data(repeating: UInt8(index), count: 32).base64EncodedString()
      return AppRemover.decode(
        output(
          """
          sent
          {"reply":"completed","listed":false,"othersUnchanged":true,"inventoryTag":"\(tag)","availableBefore":\(index)000000000,"availableAfter":\(index + 1)000000000}

          """))
    }
    let model = try await ready(
      store,
      authorize: { reason in
        reasons.withLock { $0.append(reason) }
        XCTAssertTrue(store.records.isEmpty)
        return .verified
      },
      remove: { request in
        let index = sent.withLock {
          $0.append(request)
          return $0.count
        }
        // The current app is already on disk, and every earlier one has its result.
        XCTAssertEqual(store.records.count, index)
        XCTAssertEqual(store.records.first?.outcome, .started)
        XCTAssertEqual(store.records.dropFirst().filter { $0.outcome != .removed }.count, 0)
        return replies[index - 1]
      })
    let chosen = model.deletableApps
    XCTAssertEqual(chosen.count, 3)
    XCTAssertEqual(model.storageReviewApps.count, 4)
    model.planRemoval()
    let plan = try XCTUnwrap(model.removalPlan)
    XCTAssertEqual(plan.apps, chosen)
    for checks in [
      RemovalChecks(), RemovalChecks(personal: true, backedUp: true),
      RemovalChecks(backedUp: true, savedData: true),
    ] {
      model.confirmRemoval(plan, checks: checks)
      XCTAssertFalse(model.checkingOwner)
    }
    model.confirmRemoval(plan, checks: agreed)
    model.confirmRemoval(plan, checks: agreed)
    try await settle(model)
    let requests = sent.withLock { $0 }
    XCTAssertEqual(requests.map(target), chosen.map(\.id))
    XCTAssertEqual(requests.map { $0[33..<65].first }, [3, 3, 3])
    XCTAssertEqual(requests.map { $0[65..<97].first }, [5, 1, 2])
    XCTAssertEqual(reasons.withLock { $0.count }, 1, "One authentication covers the list.")
    XCTAssertTrue(reasons.withLock { $0[0].contains("3 apps") })
    XCTAssertEqual(model.apps.map(\.id), [Self.id("Half App")])
    XCTAssertEqual(model.storageReviewIDs, [Self.id("Half App")])
    XCTAssertEqual(store.records.map(\.outcome), [.removed, .removed, .removed])
    XCTAssertEqual(Set(store.records.map(\.batch)), [plan.id])
    let run = RemovalRun(records: store.records)
    XCTAssertTrue(run.summary.hasPrefix("3 apps deleted"))
    XCTAssertEqual(
      run.freeSpaceLabel, "\(storageLabel(1_000_000_000)) → \(storageLabel(4_000_000_000))")
    XCTAssertEqual(model.page, .history)
    XCTAssertNil(model.removalNote)
    XCTAssertFalse(model.needsRescan)
    model.confirmRemoval(plan, checks: agreed)
    try await settle(model)
    XCTAssertEqual(sent.withLock { $0.count }, 3, "An approval works once.")
  }

  @MainActor
  func testRunStopsWhenAResultIsUncertainAndKeepsTheList() async throws {
    let store = MemoryStore()
    let sent = OSAllocatedUnfairLock(initialState: [String]())
    let scans = OSAllocatedUnfairLock(initialState: 0)
    let good = AppRemover.decode(output("sent\n\(deleted)\n"))
    let model = try await ready(
      store,
      read: { _ in
        let scan = scans.withLock {
          $0 += 1
          return $0
        }
        if scan == 2 { throw ScanError.unavailable }
        return try Self.phone(Array(Self.names.prefix(3).dropFirst(scan == 1 ? 0 : 1)))
      },
      remove: { request in
        let count = sent.withLock {
          $0.append(self.target(request))
          return $0.count
        }
        return count == 1 ? good : .sent(nil)
      })
    let chosen = model.deletableApps
    XCTAssertEqual(chosen.first?.displayLabel, "Pocket Trails")
    try approve(model)
    try await settle(model)
    XCTAssertEqual(sent.withLock { $0 }, chosen.prefix(2).map(\.id))
    XCTAssertEqual(store.records.map(\.outcome), [.unknown, .removed])
    XCTAssertTrue(try XCTUnwrap(model.removalNote).contains("1 app wasn’t"))
    XCTAssertTrue(model.needsRescan)
    XCTAssertFalse(model.canRemove)
    let left = Set(chosen.dropFirst().map(\.id) + [Self.id("Half App")])
    model.refresh()
    model.scanUSB()
    try await settle(model)
    XCTAssertFalse(model.canRemove, "A failed scan doesn’t clear the uncertainty.")
    model.refresh()
    model.scanUSB()
    try await settle(model)
    XCTAssertEqual(model.storageReviewIDs, left, "The owner doesn’t have to choose again.")
    XCTAssertTrue(model.canRemove)
    XCTAssertNil(model.removalPlan)
    XCTAssertEqual(sent.withLock { $0.count }, 2, "A new scan never resumes a run.")
  }

  @MainActor
  func testDeclinedAppIsSkippedAndStopEndsTheRun() async throws {
    let declined = AppRemover.decode(
      output("sent\n{\"reply\":\"refused\",\"listed\":true,\"othersUnchanged\":true}\n"))
    let good = AppRemover.decode(output("sent\n\(deleted)\n"))
    for stops in [false, true] {
      let store = MemoryStore()
      let sent = OSAllocatedUnfairLock(initialState: [Data]())
      var model: AppModel!
      model = try await ready(
        store,
        remove: { request in
          let count = sent.withLock {
            $0.append(request)
            return $0.count
          }
          if stops { DispatchQueue.main.sync { MainActor.assumeIsolated { model.stopRemoval() } } }
          return count == 1 ? declined : good
        })
      try approve(model)
      try await settle(model)
      XCTAssertEqual(sent.withLock { $0.map { $0[65..<97].first } }, stops ? [5] : [5, 5, 9])
      XCTAssertEqual(
        store.records.map(\.outcome), stops ? [.refused] : [.removed, .removed, .refused])
      XCTAssertEqual(model.deletableApps.count, stops ? 3 : 1)
      XCTAssertEqual(model.removalNote == nil, !stops)
      XCTAssertFalse(model.needsRescan)
    }
  }

  @MainActor
  func testNothingIsSentWithoutCurrentApprovalAndASavedRecord() async throws {
    for change in [
      "denied", "cancelled", "sheet", "keep", "list", "scan", "expired", "disk", "log",
    ] {
      let store = MemoryStore()
      store.failRead = change == "log"
      var time = ContinuousClock.now
      var model: AppModel!
      model = try await ready(
        store, now: { time },
        authorize: { _ in
          switch change {
          case "sheet": model.cancelRemoval()
          case "keep": model.setKeep(.connection, for: model.deletableApps[1])
          case "list": model.toggleStorageReview(model.deletableApps[1])
          case "scan":
            model.refresh()
            model.scanUSB()
          case "expired": time = time.advanced(by: .seconds(1800))
          case "disk": store.failWrite = true
          default: break
          }
          return change == "denied" ? .denied : change == "cancelled" ? .cancelled : .verified
        },
        remove: { _ in
          XCTFail("Must not send: \(change)")
          return .sent(nil)
        })
      model.planRemoval()
      XCTAssertEqual(model.removalPlan == nil, change == "log")
      if let plan = model.removalPlan { model.confirmRemoval(plan, checks: agreed) }
      try await settle(model)
      XCTAssertNil(model.removalPlan, change)
      XCTAssertNil(model.removing, change)
      XCTAssertTrue(model.removals.isEmpty && store.records.isEmpty, change)
      XCTAssertEqual(model.apps.count, 4, change)
    }
  }

  @MainActor
  func testUncertainOrBlockedResultsKeepTheAppAndNeverRepeat() async throws {
    for (text, status, killed, outcome, rescan) in [
      ("sent\n", Int32(15), true, RemovalRecord.Outcome.unknown, true),
      ("sent\nnot json\n", 0, false, .unknown, true),
      (deleted.replacingOccurrences(of: "true", with: "false"), 0, false, .unknown, true),
      (deleted.replacingOccurrences(of: "completed", with: "lost"), 0, false, .unknown, true),
      (#"{"reply":"completed","listed":true,"othersUnchanged":true}"#, 0, false, .unknown, true),
      (#"{"reply":"completed","listed":null}"#, 0, false, .unknown, true),
      (#"{"reply":"refused","listed":true,"othersUnchanged":false}"#, 0, false, .refused, false),
      ("", 30, false, .notSent, true), ("", 31, false, .notSent, true),
      ("", 21, false, .notSent, false), ("", 15, true, .notSent, false),
    ] {
      let store = MemoryStore()
      let count = OSAllocatedUnfairLock(initialState: 0)
      let result = AppRemover.decode(
        output(text.hasPrefix("{") ? "sent\n\(text)\n" : text, status: status, killed: killed))
      let model = try await ready(
        store,
        remove: { _ in
          count.withLock { $0 += 1 }
          return result
        })
      try approve(model)
      try await settle(model)
      XCTAssertEqual(count.withLock { $0 }, 1, "The run stops here: \(text)")
      XCTAssertEqual(store.records.map(\.outcome), [outcome], text)
      XCTAssertFalse(try XCTUnwrap(store.records.first).note.isEmpty)
      XCTAssertEqual(model.apps.count, 4)
      XCTAssertEqual(model.needsRescan, rescan, text)
      XCTAssertEqual(model.canRemove, !rescan, text)
    }
  }

  @MainActor
  func testSensitiveAppsNeedOneMoreConfirmation() async throws {
    let store = MemoryStore()
    let sent = OSAllocatedUnfairLock(initialState: [Data]())
    let good = AppRemover.decode(output("sent\n\(deleted)\n"))
    let model = try await ready(
      store, ["Tiny Racer", "Sample Bank", "Sample VPN"],
      remove: { request in
        sent.withLock { $0.append(request) }
        return good
      })
    model.planRemoval()
    let plan = try XCTUnwrap(model.removalPlan)
    XCTAssertEqual(plan.needsCare.map(\.name), ["Sample Bank", "Sample VPN"])
    XCTAssertTrue(plan.needsCare.allSatisfy { !DeletionRules.warnings(for: $0).isEmpty })
    model.confirmRemoval(plan, checks: agreed)
    XCTAssertFalse(model.checkingOwner)
    var checks = agreed
    checks.keepsAccess = true
    model.confirmRemoval(plan, checks: checks)
    try await settle(model)
    let kinds = Dictionary(uniqueKeysWithValues: sent.withLock { $0 }.map { (target($0), $0[0]) })
    XCTAssertEqual(
      kinds, [Self.id("Tiny Racer"): 1, Self.id("Sample Bank"): 2, Self.id("Sample VPN"): 2])
    XCTAssertEqual(store.records.map(\.outcome), [.removed, .removed, .removed])
  }

  func testReadsHistorySavedBefore040() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalRemovalStore(directory: root)
    var record = RemovalRecord(
      id: UUID(), date: Date(timeIntervalSince1970: 1_800_000_000), device: "Test phone",
      name: "Game", appID: "example.game", version: "v1", bytes: 5)
    record.outcome = .removed
    try store.save([record])
    let file = root.appendingPathComponent("removals.json")
    XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("batch"))
    XCTAssertEqual(try store.load(), [record])
    let moved = LocalRemovalStore(
      directory: root.appendingPathExtension("new"), previous: root)
    defer { try? FileManager.default.removeItem(at: moved.directory) }
    XCTAssertEqual(try moved.load(), [record])
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    XCTAssertEqual(try moved.load(), [record])
  }

  @MainActor
  func testInterruptedDeletionIsUnknownAfterRelaunchAndIsNotRepeated() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalRemovalStore(directory: root)
    XCTAssertEqual(try store.load(), [])
    let record = RemovalRecord(
      id: UUID(), date: Date(timeIntervalSince1970: 1_800_000_000), device: "Test phone",
      name: "Game", appID: "example.game", version: "v1", bytes: 5)
    try store.save([record])
    XCTAssertEqual(try store.load(), [record])
    let file = root.appendingPathComponent("removals.json")
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
    XCTAssertEqual(mode as? Int, 0o600)
    let reopened = AppModel(
      removalStore: store,
      removeApp: { _ in
        XCTFail("A relaunch must not resume")
        return .sent(nil)
      })
    XCTAssertEqual(reopened.removals.map(\.outcome), [.unknown])
    XCTAssertNil(reopened.removing)
    try Data("broken".utf8).write(to: file)
    let broken = AppModel(removalStore: store)
    XCTAssertTrue(broken.removalLogUnavailable)
    broken.clearRemovalHistory()
    XCTAssertFalse(broken.removalLogUnavailable)
    XCTAssertEqual(try store.load(), [])
  }

  @MainActor
  func testDeletionScreensFit() async throws {
    _ = NSApplication.shared
    let store = MemoryStore()
    let window = NSSize(width: 910, height: 600)
    let good = AppRemover.decode(output("sent\n\(deleted)\n"))
    let declined = AppRemover.decode(
      output("sent\n{\"reply\":\"refused\",\"listed\":true,\"othersUnchanged\":true}\n"))
    let gate = DispatchSemaphore(value: 0)
    let count = OSAllocatedUnfairLock(initialState: 0)
    let model = try await ready(
      store, Self.names,
      remove: { _ in
        let index = count.withLock {
          $0 += 1
          return $0
        }
        if index == 4 { gate.wait() }
        return index == 2 ? declined : good
      })
    let care = try await ready(
      MemoryStore(), ["Tiny Racer", "Sample Bank", "Coupon Box"], remove: { _ in good })
    care.planRemoval()
    var all = agreed
    all.keepsAccess = true
    try await renderView(
      RemovalSheet(model: care, plan: try XCTUnwrap(care.removalPlan), checks: all)
        .background(Color(nsColor: .windowBackgroundColor)),
      size: NSSize(width: 540, height: 470), name: "delete-sensitive")
    try await renderView(
      AppDetails(model: care, app: try XCTUnwrap(care.apps.first { $0.needsCare })),
      size: NSSize(width: 540, height: 560), name: "details-sensitive")
    model.page = .review
    try await renderView(RootView(model: model), size: window, name: "delete-review")
    model.planRemoval()
    let plan = try XCTUnwrap(model.removalPlan)
    let sheet = RemovalSheet(model: model, plan: plan, checks: agreed)
      .background(Color(nsColor: .windowBackgroundColor))
    try await renderView(sheet, size: NSSize(width: 540, height: 590), name: "delete-confirm")
    model.confirmRemoval(plan, checks: agreed)
    for _ in 0..<300 where model.removalsDone < 3 { try await Task.sleep(for: .milliseconds(10)) }
    try await renderView(RootView(model: model), size: window, name: "delete-progress")
    model.stopRemoval()
    gate.signal()
    try await settle(model)
    try await renderView(
      RootView(model: model), size: window, name: "delete-history", appearance: .darkAqua)
  }
}
