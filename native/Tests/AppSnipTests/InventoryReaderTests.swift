import AppKit
import XCTest

@testable import AppSnip

final class InventoryReaderTests: XCTestCase {
  func testUSBErrorsDoNotMisreportMacFailuresAsPhoneTrust() {
    let privatePayload = Data("example.private".utf8)
    for status: Int32 in [16, 17, 18, 19, 20, 21, 22, 23] {
      XCTAssertThrowsError(try USBReader.decode(privatePayload, status: status, reason: .exit)) {
        let message = $0.localizedDescription
        XCTAssertTrue(message.contains("USB-\(status)"), message)
        XCTAssertFalse(message.contains("example.private"))
        XCTAssertNotEqual($0 as? ScanError, .trust)
      }
    }
    XCTAssertThrowsError(try USBReader.decode(Data(), status: 12, reason: .exit)) {
      XCTAssertEqual($0 as? ScanError, .trust)
    }
    XCTAssertThrowsError(try USBReader.decode(Data(), status: 12, reason: .uncaughtSignal)) {
      XCTAssertEqual($0 as? ScanError, .unavailable)
    }
  }

  private func report(_ rows: [[String: Any]]) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
      "appCount": rows.count, "unmatchedKeeps": 0, "apps": rows,
    ])
  }

  private func app(_ id: String) -> [String: Any] {
    [
      "bundleId": id, "name": "Sample App", "protected": true,
      "keepById": true, "reviewRank": NSNull(),
    ]
  }

  func testUnknownAndZeroRemainDistinct() throws {
    var row = app("example.test")
    row["unverifiedStorage"] = ["staticDiskUsage": 0]
    row["name"] = "Invisible\u{202e}label"
    let first = try XCTUnwrap(InventoryReader.decode(report([row])).apps.first)
    XCTAssertEqual(first.appBytes, 0)
    XCTAssertNil(first.dataBytes)
    XCTAssertNil(first.totalBytes)
    XCTAssertEqual(first.name, "Unknown name")
    XCTAssertEqual(first.displayLabel, "test")
    XCTAssertNil(first.activeDays)
    XCTAssertTrue(first.isProtected)
    XCTAssertFalse(first.canSelect)
  }

  func testAccessKeywordsPermitStorageInspectionButNotRemovalOrManagedOverrides() throws {
    var vpn = app("example.mail.vpn")
    vpn["applicationType"] = "User"
    vpn["reason"] = "VPN keyword"
    var mail = app("example.inbox")
    mail["applicationType"] = "User"
    mail["reason"] = "Mail keyword"
    let data = try report([vpn, mail])
    let rows = try InventoryReader.decode(data).apps
    XCTAssertTrue(rows.allSatisfy { $0.decision == .checkAccess && $0.canReviewStorage })
    XCTAssertTrue(rows.allSatisfy { $0.isProtected && !$0.canSelect })
    let usage = UsageResult(
      summary: ActivitySummary(
        asOfUtcDay: Int(Date().timeIntervalSinceReferenceDate / 86_400),
        indexedDays: 2, windowDays: 30, matchedDays: 2, observedApps: 1, skippedRecords: 0,
        unmatchedGains: 0),
      focus: [.init(days: 2, daysAgo: 0), nil])
    let observed = try usage.applying(to: rows)
    XCTAssertEqual(observed.first?.activeDays, 2)
    XCTAssertTrue(observed.allSatisfy { $0.decision == .checkAccess && !$0.canSelect })

    for (key, value) in [
      ("applicationType", "Managed" as Any), ("applicationType", "Enterprise"),
      ("applicationType", "System"), ("deviceFlags", ["removable": false]),
      ("deviceFlags", ["appClip": true]), ("deviceFlags", ["demoted": true]),
      ("reason", "Work or managed"),
    ] {
      var restricted = vpn
      restricted[key] = value
      let row = try XCTUnwrap(InventoryReader.decode(report([restricted])).apps.first)
      XCTAssertEqual(row.decision, .protected)
      XCTAssertFalse(row.canReviewStorage)
    }
  }

  func testDeletionRulesRejectProtectedAndIncompleteApps() throws {
    var row = app("example.game")
    row["applicationType"] = "User"
    row["version"] = "1.0"
    row["build"] = "25"
    row["unverifiedStorage"] = ["staticDiskUsage": 12_000_000, "dynamicDiskUsage": 0]
    let payload = try report([row])
    let deletable = AppFilters(policy: .deletable)
    var observed = try XCTUnwrap(InventoryReader.decode(payload).apps.first)
    XCTAssertNil(DeletionRules.restriction(for: observed))
    XCTAssertTrue(deletable.matches(observed))
    observed.activeDays = 1
    XCTAssertNil(DeletionRules.restriction(for: observed), "Recent use is a warning, not a veto.")
    XCTAssertEqual(DeletionRules.warnings(for: observed).count, 1)
    row["reason"] = "Sensitive category signal"
    let bank = try XCTUnwrap(InventoryReader.decode(report([row])).apps.first)
    XCTAssertEqual(bank.decision, .sensitive)
    XCTAssertNil(DeletionRules.restriction(for: bank))
    row["reason"] = nil
    for (field, value, reason) in [
      ("deviceFlags", ["removable": false] as Any, DeletionRules.Restriction.protected),
      ("reason", "Work or managed", .protected),
      ("version", NSNull(), .identity), ("build", NSNull(), .identity),
      ("name", NSNull(), .identity), ("unverifiedStorage", NSNull(), .size),
    ] {
      var candidate = row
      candidate[field] = value
      let app = try XCTUnwrap(InventoryReader.decode(report([candidate])).apps.first)
      XCTAssertEqual(DeletionRules.restriction(for: app), reason, field)
      XCTAssertFalse(deletable.matches(app), field)
    }
  }

  func testDeviceIconsAndFallbackNames() throws {
    let bitmap = try XCTUnwrap(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 32,
        pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    var user = app("example.Puzzle")
    user["applicationType"] = "User"
    user["name"] = NSNull()
    user["bundleName"] = "Puzzle Trail"
    user["iconPNG"] = png.base64EncodedString()
    let payload = try report([user])
    let row = try XCTUnwrap(InventoryReader.decode(payload).apps.first)
    XCTAssertEqual(row.displayLabel, "Puzzle Trail")
    XCTAssertEqual(row.nameSource, .bundle)
    XCTAssertNotNil(row.icon)
    XCTAssertTrue(row.isProtected && !row.canSelect)
    user["bundleName"] = "\u{202e}Puzzle"
    user["iconPNG"] = "invalid"
    let fallback = try XCTUnwrap(InventoryReader.decode(report([user])).apps.first)
    XCTAssertNil(fallback.icon)
    XCTAssertEqual(fallback.displayLabel, "Puzzle")
    XCTAssertEqual(fallback.nameSource, .identifier)
  }

  func testRejectsAmbiguityAndUntrustedSnapshots() throws {
    let row = app("example.test")
    XCTAssertThrowsError(try InventoryReader.decode(report([row, app("example.Test")])))
    for (key, value) in [
      ("protected", false as Any), ("keepById", false), ("reviewRank", 1),
      ("bundleId", "example..test"), ("unverifiedStorage", ["staticDiskUsage": -1]),
      ("unverifiedStorage", ["dynamicDiskUsage": Int64.max]),
    ] {
      var bad = row
      bad[key] = value
      XCTAssertThrowsError(try InventoryReader.decode(report([bad])), key)
    }
    XCTAssertThrowsError(try InventoryReader.decode(Data()))
    XCTAssertThrowsError(
      try InventoryReader.decode(Data(repeating: 0, count: InventoryReader.limit + 1)))
  }

  func testScansCannotSupplyEligibilityEvenWithTheSameDemoID() throws {
    var row = app("example.appsnip.summit")
    row["isDemo"] = true
    row["decision"] = "remove"
    row["version"] = "2.1"
    row["build"] = "42"
    row["applicationType"] = "User"
    row["deviceFlags"] = ["removable": true]
    row["unverifiedStorage"] = ["staticDiskUsage": 500_000_000, "dynamicDiskUsage": 0]
    row["demoEligibility"] =
      [
        "personal": true, "unmanaged": true, "recovery": "redownloadable", "noLongerNeeded": true,
      ] as [String: Any]
    let data = try report([row])
    let decoded = try XCTUnwrap(InventoryReader.decode(data).apps.first)
    XCTAssertNil(decoded.demoEligibility)
    XCTAssertEqual(decoded.removalBlocker, .readOnly)
    XCTAssertTrue(decoded.isProtected)
    XCTAssertFalse(decoded.canSelect || decoded.canConfirmIntent)
  }

}
