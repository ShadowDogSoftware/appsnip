import XCTest
import zlib

@testable import AppSnip

final class ActivityTallyTests: XCTestCase {
  private let day = 86_400.0
  private let now = Date(timeIntervalSinceReferenceDate: 100 * 86_400)

  private func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
  }

  private func event(_ id: String, day time: Double, opened: Bool = true) -> [UInt8] {
    [0x10, 1, 0x18, opened ? 1 : 0, 0x21] + bytes((time * day).bitPattern)
      + [0x32, UInt8(id.utf8.count)] + Array(id.utf8)
  }

  private func file(_ records: [(state: UInt32, payload: [UInt8])]) -> [UInt8] {
    var file = Array("SEGB".utf8) + bytes(UInt32(records.count))
    file += [UInt8](repeating: 0, count: 24)
    var trailer = [UInt8]()
    for (state, payload) in records {
      file += bytes(UInt32(crc32(0, payload, UInt32(payload.count)))) + [0, 0, 0, 0] + payload
      trailer += bytes(UInt32(file.count - 32)) + bytes(state) + bytes((100 * day).bitPattern)
      while file.count % 4 != 0 { file.append(0) }
    }
    return file + trailer
  }

  private func result(_ ids: [String], _ files: [UInt8]...) throws -> UsageResult {
    var tally = try ActivityTally(ids: ids, now: now)
    for file in files { try tally.add(file) }
    return try tally.result()
  }

  func testCountsDaysOnlyForExactAppsInTheWindow() throws {
    let result = try result(
      ["example.Other", "example.Game"],
      file([
        (1, event("example.Game", day: 70.9)),  // Too old.
        (1, event("example.Game", day: 71.2)),
        (3, event("example.Other", day: 98)),  // Deleted record.
        (1, event("example.Other", day: 99, opened: false)),
      ]),
      file([
        (1, event("example.game", day: 99)),  // Different capitalization.
        (1, event("example.Game", day: 99.1)),
        (1, event("example.Game", day: 99.5)),  // Same day.
        (1, event("example.Other", day: 101)),  // In the future.
        (1, [0x32, 127]),  // Cut short.
      ]))
    XCTAssertEqual(result.focus, [nil, .init(days: 2, daysAgo: 1)])
    XCTAssertEqual(result.summary.observedApps, 1)
    XCTAssertEqual(result.summary.matchedDays, 2)
    XCTAssertEqual(result.summary.unmatchedGains, 1)
    XCTAssertEqual(result.summary.skippedRecords, 2)
    XCTAssertEqual(result.summary.asOfUtcDay, 100)
  }

  func testLookalikeTextIsNotTheSameApp() throws {
    // Swift considers the Kelvin sign equal to K.
    XCTAssertEqual("example.\u{212A}", "example.K")
    XCTAssertThrowsError(
      try result(["example.K"], file([(1, event("example.\u{212A}", day: 99))]))
    ) { XCTAssertEqual($0 as? UsageIssue, .noMatches) }
  }

  func testDamagedFilesAreRejected() throws {
    let good = file([(1, event("example.Game", day: 99))])
    XCTAssertNoThrow(try result(["example.Game"], good))
    let trailer = good.count - 16
    for (offset, change) in [
      (0, Array("BAD!".utf8)), (4, bytes(UInt32.max)), (32, [good[32] ^ 1]), (45, [good[45] ^ 1]),
      (trailer, bytes(UInt32.max)), (trailer, bytes(UInt32(8))), (trailer + 4, bytes(UInt32(99))),
      (trailer + 8, bytes(Double.nan.bitPattern)),
    ] {
      var bad = good
      bad.replaceSubrange(offset..<offset + change.count, with: change)
      XCTAssertThrowsError(try result(["example.Game"], bad), "\(offset)") {
        XCTAssertEqual($0 as? UsageIssue, .unsupported)
      }
    }
    for size in 0..<good.count {
      XCTAssertThrowsError(try result(["example.Game"], Array(good.prefix(size))), "\(size)")
    }
  }

  func testSomethingSyncedDuringTheCheckIsNotAnError() throws {
    var newer = file([(1, event("example.Game", day: 99))])
    newer.replaceSubrange((newer.count - 8)..<newer.count, with: bytes((101 * day).bitPattern))
    XCTAssertEqual(try result(["example.Game"], newer).summary.observedApps, 1)
  }

  func testInvalidEventsAreSkipped() throws {
    let valid = event("example.Game", day: 99)
    let events: [[UInt8]] = [
      valid + [0x18, 1],  // Two answers to one question.
      [UInt8](repeating: 0xff, count: 12), [0x21, 1], Array(valid.dropLast(14)),
      [0x4a] + [UInt8](repeating: 0xff, count: 9) + [1] + valid,  // Longer than the record.
    ]
    let result = try result(["example.Game"], file(([valid] + events).map { (1, $0) }))
    XCTAssertEqual(result.summary.skippedRecords, events.count)
    XCTAssertEqual(result.focus, [.init(days: 1, daysAgo: 1)])
    XCTAssertThrowsError(try ActivityTally(ids: ["example.a", "example.a"]))
    XCTAssertThrowsError(try ActivityTally(ids: []))
  }
}
