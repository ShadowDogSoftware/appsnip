import Foundation
import zlib

// Counts the days each scanned app was opened, from synced Screen Time files. The format is
// undocumented, so anything unexpected rejects the whole file. No event is kept: each app
// has one bit per UTC day, and apps outside the scan are only counted.
struct ActivityTally {
  static let window = 30
  private static let day = 86_400.0

  private let ids: [String]
  private let now: Double
  private var today: Int { Int(now / Self.day) }
  // Compared as bytes, because Swift treats some different Unicode text as equal.
  private var days: [ArraySlice<UInt8>: UInt32]
  private var indexed = Set<Int>()
  private var skipped = 0
  private var unmatched = 0

  init(ids: [String], now: Date = Date()) throws {
    self.ids = ids
    self.now = now.timeIntervalSinceReferenceDate
    days = Dictionary(ids.map { (ArraySlice($0.utf8), 0) }) { first, _ in first }
    guard (1...5000).contains(ids.count), days.count == ids.count,
      ids.allSatisfy(InventoryReader.validID)
    else { throw UsageIssue.unsupported }
  }

  // Counts a whole file or nothing.
  mutating func add(_ file: [UInt8]) throws {
    var next = self
    try next.read(file)
    self = next
  }

  // A file has a 32-byte header, padded records, then a 16-byte entry per record. Deleted
  // records still mark where the next one starts, but don't count as activity.
  private mutating func read(_ file: [UInt8]) throws {
    guard file.count >= 32, file.starts(with: Array("SEGB".utf8)),
      let count = file[4...].number(UInt32.self), count <= 1_000_000,
      32 + 16 * Int(count) <= file.count
    else { throw UsageIssue.unsupported }
    let trailer = file.count - 16 * Int(count)
    var records = [Int: Bool]()
    for start in stride(from: trailer, to: file.count, by: 16) {
      guard let end = file[start...].number(UInt32.self).map(Int.init),
        let state = file[(start + 4)...].number(UInt32.self),
        let bits = file[(start + 8)...].number(UInt64.self)
      else { throw UsageIssue.unsupported }
      if state == 4 || (state == 0 && end == 0) { continue }
      guard state == 1 || state == 3, end > 8, 32 + end <= trailer,
        records.updateValue(state == 1, forKey: end) == nil
      else { throw UsageIssue.unsupported }
      guard state == 1 else { continue }
      let time = Double(bitPattern: bits)
      guard time.isFinite, time > 0 else { throw UsageIssue.unsupported }
      // The phone may have just synced something newer than the start of this check.
      if time <= now { indexed.insert(Int(time / Self.day)) }
    }
    var start = 0
    for (end, written) in records.sorted(by: { $0.key < $1.key }) {
      let record = 32 + start
      let size = end - start
      start = (end + 3) / 4 * 4
      guard written else { continue }
      guard (9...1_048_576).contains(size), let expected = file[record...].number(UInt32.self)
      else { throw UsageIssue.unsupported }
      let payload = file[(record + 8)..<(record + size)]
      let checksum = payload.withUnsafeBufferPointer {
        crc32(0, $0.baseAddress, uInt($0.count))
      }
      guard UInt32(truncatingIfNeeded: checksum) == expected else {
        throw UsageIssue.unsupported
      }
      tally(payload)
    }
  }

  private mutating func tally(_ payload: ArraySlice<UInt8>) {
    guard let event = FocusEvent(payload), event.time > 0, event.time <= now else {
      skipped += 1
      return
    }
    let age = today - Int(event.time / Self.day)
    guard event.gained, age < Self.window else { return }
    if days[event.id] == nil { unmatched += 1 } else { days[event.id]! |= 1 << age }
  }

  func result(damaged: Int = 0) throws -> UsageResult {
    let all = days.values.reduce(0, |)
    guard all != 0 else { throw UsageIssue.noMatches }
    return UsageResult(
      summary: ActivitySummary(
        asOfUtcDay: today, indexedDays: indexed.filter { today - $0 < Self.window }.count,
        windowDays: Self.window, matchedDays: all.nonzeroBitCount,
        observedApps: days.values.filter { $0 != 0 }.count, skippedRecords: skipped + damaged,
        unmatchedGains: unmatched),
      focus: ids.map { id in
        guard let mask = days[ArraySlice(id.utf8)], mask != 0 else { return nil }
        return UsageResult.Focus(days: mask.nonzeroBitCount, daysAgo: mask.trailingZeroBitCount)
      })
  }
}

// One protobuf message: field 3 says if the app came to the front, 4 is the time and 6 the ID.
private struct FocusEvent {
  let gained: Bool
  let time: Double
  let id: ArraySlice<UInt8>

  init?(_ message: ArraySlice<UInt8>) {
    var data = message
    var gained: Bool?
    var time: Double?
    var id: ArraySlice<UInt8>?
    while !data.isEmpty {
      guard let key = data.varint() else { return nil }
      switch (key >> 3, key & 7) {
      case (3, 0) where gained == nil:
        guard let value = data.varint(), value <= 1 else { return nil }
        gained = value == 1
      case (4, 1) where time == nil:
        guard let bits = data.number(UInt64.self) else { return nil }
        time = Double(bitPattern: bits)
        data = data.dropFirst(8)
      case (6, 2) where id == nil:
        guard let size = data.varint(), size > 0, size <= UInt64(data.count) else { return nil }
        let text = data.prefix(Int(size))
        guard String(bytes: text, encoding: .utf8) != nil else { return nil }
        id = text
        data = data.dropFirst(Int(size))
      case (0, _), (3, _), (4, _), (6, _): return nil
      case (_, 0): guard data.varint() != nil else { return nil }
      case (_, 1): guard data.skip(8) else { return nil }
      case (_, 2): guard let size = data.varint(), data.skip(size) else { return nil }
      case (_, 5): guard data.skip(4) else { return nil }
      default: return nil
      }
    }
    guard let gained, let time, let id else { return nil }
    (self.gained, self.time, self.id) = (gained, time, id)
  }
}

extension ArraySlice<UInt8> {
  // Little-endian, or nil if there aren't enough bytes.
  fileprivate func number<T: FixedWidthInteger>(_: T.Type) -> T? {
    let size = MemoryLayout<T>.size
    guard count >= size else { return nil }
    return prefix(size).reversed().reduce(0) { $0 << 8 | T($1) }
  }

  fileprivate mutating func varint() -> UInt64? {
    var value: UInt64 = 0
    for shift in stride(from: UInt64(0), to: 64, by: 7) {
      guard let byte = popFirst(), shift < 63 || byte <= 1 else { return nil }
      value |= UInt64(byte & 127) << shift
      if byte < 128 { return value }
    }
    return nil
  }

  fileprivate mutating func skip(_ size: UInt64) -> Bool {
    guard size <= UInt64(count) else { return false }
    self = dropFirst(Int(size))
    return true
  }
}
