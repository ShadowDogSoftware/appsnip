import Foundation
import SQLite3

enum UsageFolder: String, CaseIterable {
  case sync = "Biome/sync"
  case models = "Application Support/Knowledge"
  case activity = "Biome/streams/restricted/App.InFocus/remote"

  var displayPath: String { "~/Library/" + rawValue }
  var folderName: String { (rawValue as NSString).lastPathComponent }

  var purpose: String {
    switch self {
    case .sync: "identify synced devices"
    case .models: "check the iPhone model"
    case .activity: "read activity for the confirmed phone"
    }
  }

  func url(in library: URL) -> URL {
    library.appendingPathComponent(rawValue, isDirectory: true)
  }
}

enum UsageIssue: Error, Equatable {
  case savedConnection
  case permission(UsageFolder)
  case missingActivityFolder
  case unavailable, waiting, ambiguous, mismatch, changing, unsupported, noMatches, timeout

  var message: String {
    switch self {
    case .savedConnection:
      "AppSnip couldn’t access the saved connection in your Mac keychain. Review usage insights in Privacy or continue with storage only."
    case .permission(let folder):
      "macOS prevented access. Allow the suggested folder to \(folder.purpose), or continue without usage. This permission may cover other files in that folder."
    case .missingActivityFolder:
      "The synced activity folder isn’t available on this Mac. Don’t create it. Check that Screen Time on your Mac shows activity for this iPhone, then recheck after syncing."
    case .unavailable: "Reconnect the iPhone and run a new USB scan before setting up usage."
    case .waiting:
      "No matching synced data yet. Check that this iPhone appears in Screen Time on the Mac. Sync can take time."
    case .ambiguous:
      "More than one possible device or conflicting links. AppSnip won’t guess which phone is yours."
    case .mismatch:
      "There’s no reliable Screen Time match for this iPhone. Check that this phone shares activity with the same Apple Account on this Mac. Storage still works without usage."
    case .changing: "Sync data changed during the check. Try again after syncing finishes."
    case .unsupported:
      "AppSnip couldn’t verify this activity format. Storage analysis is still available."
    case .noMatches: "No matching app activity was found for this scan. Usage remains unknown."
    case .timeout: "The activity check took too long. Try again later."
    }
  }
}

struct UsagePeer: Equatable {
  let id: String
  let link: String
  let matchedName: Bool
  let matchedBuild: Bool
}

struct UsageResult: Decodable {
  struct Focus: Decodable {
    let days: Int
    let daysAgo: Int
  }
  let summary: ActivitySummary
  let focus: [Focus?]

  func applying(to apps: [PhoneApp]) throws -> [PhoneApp] {
    let today = Int(Date().timeIntervalSinceReferenceDate / 86_400)
    guard focus.count == apps.count, apps.allSatisfy({ !$0.isDemo && $0.isUSBUserApp }),
      summary.windowDays == 30, let end = summary.asOfUtcDay, (today - 1...today).contains(end),
      summary.observedApps > 0, summary.observedApps == focus.compactMap({ $0 }).count,
      (1...30).contains(summary.matchedDays), (1...30).contains(summary.indexedDays),
      summary.skippedRecords >= 0, summary.unmatchedGains >= 0
    else { throw UsageIssue.unsupported }
    return try zip(apps, focus).map { original, evidence in
      guard let evidence else { return original }
      guard (1...summary.matchedDays).contains(evidence.days), (0..<30).contains(evidence.daysAgo),
        evidence.days + evidence.daysAgo <= 30
      else { throw UsageIssue.unsupported }
      var app = original
      app.activeDays = evidence.days
      app.daysAgo = evidence.daysAgo
      if app.decision == .unknown {
        app.decision = .keep
        app.reason = "Used recently on this iPhone."
      }
      return app
    }
  }
}

protocol UsageReading: Sendable {
  func match(_ phone: PhoneHints, saved: UsageConnection?) throws -> UsagePeer
  func collect(_ phone: PhoneHints, peer: UsagePeer, ids: [String], saved: UsageConnection?) throws
    -> UsageResult
}

struct UsageReader: UsageReading {
  static let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library", isDirectory: true)
  let libraryURL: URL
  let helper: URL

  init(
    library: URL = UsageReader.library,
    helper: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AppSnipActivity")
  ) {
    self.libraryURL = library
    self.helper = helper
  }

  private struct Stamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int
  }

  private func stamp(_ url: URL, _ folder: UsageFolder, optional: Bool = false) throws -> Stamp? {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard fd >= 0 else {
      if errno == ENOENT {
        if optional { return nil }
        throw UsageIssue.waiting
      }
      if errno == EPERM || errno == EACCES { throw UsageIssue.permission(folder) }
      throw UsageIssue.unsupported
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      throw UsageIssue.unsupported
    }
    return Stamp(
      device: info.st_dev, inode: info.st_ino, size: info.st_size,
      seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec)
  }

  // SQLite's immutable mode skips pending WAL commits. Never initialize, checkpoint
  // or recover Apple's databases, even when the owning account can write them.
  private func stamps(_ database: URL, _ folder: UsageFolder) throws -> [Stamp?] {
    let entries = try ["", "-wal", "-shm", "-journal"].map {
      try stamp(URL(fileURLWithPath: database.path + $0), folder, optional: !$0.isEmpty)
    }
    guard (entries[3]?.size ?? 0) == 0 else { throw UsageIssue.changing }
    if let wal = entries[1], wal.size > 0 {
      guard wal.size >= 32, (entries[2]?.size ?? 0) >= 32768 else { throw UsageIssue.changing }
    }
    return entries
  }

  private func rows(_ folder: UsageFolder, _ file: String, _ sql: String, key: String? = nil) throws
    -> [[String?]]
  {
    let url = folder.url(in: libraryURL).appendingPathComponent(file)
    let before = try stamps(url, folder)
    let mode = (before[1]?.size ?? 0) > 0 ? "readonly_shm=1" : "immutable=1"
    var db: OpaquePointer?
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW
    let status = sqlite3_open_v2(url.absoluteString + "?mode=ro&" + mode, &db, flags, nil)
    defer { sqlite3_close(db) }
    guard status == SQLITE_OK, sqlite3_db_readonly(db, "main") == 1 else {
      throw UsageIssue.unsupported
    }
    guard
      sqlite3_exec(
        db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; PRAGMA temp_store=MEMORY;", nil, nil,
        nil) == SQLITE_OK
    else { throw UsageIssue.unsupported }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      throw UsageIssue.unsupported
    }
    defer { sqlite3_finalize(statement) }
    if let key {
      let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      guard sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK else {
        throw UsageIssue.unsupported
      }
    }
    var results: [[String?]] = []
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_DONE:
        guard try stamps(url, folder) == before else { throw UsageIssue.changing }
        return results
      case SQLITE_ROW: break
      case SQLITE_BUSY, SQLITE_LOCKED: throw UsageIssue.changing
      default: throw UsageIssue.unsupported
      }
      guard results.count < 32 else { throw UsageIssue.ambiguous }
      let fields: [String?] = try (0..<sqlite3_column_count(statement)).map { index in
        if sqlite3_column_type(statement, index) == SQLITE_NULL { return nil }
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
          let bytes = sqlite3_column_text(statement, index),
          sqlite3_column_bytes(statement, index) <= 512,
          let text = String(
            bytes: UnsafeBufferPointer(
              start: bytes, count: Int(sqlite3_column_bytes(statement, index))), encoding: .utf8),
          !text.utf8.contains(0)
        else { throw UsageIssue.unsupported }
        return text.isEmpty ? nil : text
      }
      results.append(fields)
    }
  }

  func match(_ phone: PhoneHints, saved: UsageConnection? = nil) throws -> UsagePeer {
    let peers = try rows(
      .sync, "sync.db",
      """
      SELECT device_identifier, ids_device_identifier, name,
             CASE WHEN typeof(model)='text' THEN model END,
             CASE WHEN n=1 AND m=1 THEN 'unique' END
      FROM (SELECT device_identifier, ids_device_identifier, name, model, me, platform,
            count(*) OVER (PARTITION BY device_identifier COLLATE NOCASE) AS n,
            count(*) OVER (PARTITION BY ids_device_identifier COLLATE NOCASE) AS m FROM DevicePeer)
      WHERE me=0 AND platform=2 LIMIT 33
      """)
    guard !peers.isEmpty else { throw UsageIssue.waiting }
    var match: UsagePeer?
    for peer in peers {
      try Task.checkCancellation()
      // SQL counts aliases across all rows before narrowing to the confirmed pair.
      if let saved {
        guard let id = peer[0], let link = peer[1], saved.matches(id: id, link: link) else {
          continue
        }
      }
      do {
        let candidate = try matchPeer(peer, phone: phone)
        guard match == nil else { throw UsageIssue.ambiguous }
        match = candidate
      } catch UsageIssue.mismatch {
        continue
      } catch UsageIssue.waiting where saved == nil && peers.count > 1 {
        // An unlinked device could also be the phone. Never guess from partial sync.
        throw UsageIssue.ambiguous
      }
    }
    guard let match else { throw UsageIssue.mismatch }
    return match
  }

  private func matchPeer(_ peer: [String?], phone: PhoneHints) throws -> UsagePeer {
    guard let id = peer[0], let link = peer[1], peer[4] == "unique",
      [id, link].allSatisfy({
        $0.utf8.count <= 128
          && $0.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
          }
      })
    else { throw UsageIssue.ambiguous }
    let models = try rows(
      .models, "knowledgeC.db",
      """
      SELECT ZRAPPORTID, ZMODEL FROM ZSYNCPEER WHERE ZRAPPORTID = ? COLLATE NOCASE LIMIT 2
      """, key: link)
    guard let model = models.first else { throw UsageIssue.waiting }
    guard models.count == 1, model[0] == link else { throw UsageIssue.ambiguous }
    guard model[1] == phone.product, phone.product.hasPrefix("iPhone") else {
      throw UsageIssue.mismatch
    }
    func agrees(_ left: String?, _ right: String?) throws -> Bool {
      guard let left, let right, !left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !right.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return false }
      guard left == right else { throw UsageIssue.mismatch }
      return true
    }
    let name = try agrees(peer[2], phone.name)
    let build = try agrees(peer[3], phone.build)
    guard name || build else { throw UsageIssue.mismatch }
    return UsagePeer(id: id, link: link, matchedName: name, matchedBuild: build)
  }

  func collect(_ phone: PhoneHints, peer: UsagePeer, ids: [String], saved: UsageConnection? = nil)
    throws -> UsageResult
  {
    try Task.checkCancellation()
    guard try match(phone, saved: saved) == peer else { throw UsageIssue.mismatch }
    try Task.checkCancellation()
    let root = UsageFolder.activity.url(in: libraryURL)
    let files: [URL]
    do {
      let found = try FileManager.default.contentsOfDirectory(atPath: root.path)
        .filter { $0.caseInsensitiveCompare(peer.id) == .orderedSame }
      guard !found.isEmpty else { throw UsageIssue.waiting }
      guard found == [peer.id] else { throw UsageIssue.ambiguous }
      let dir = root.appendingPathComponent(peer.id, isDirectory: true)
      guard try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
        throw UsageIssue.unsupported
      }
      files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.utf8.allSatisfy { (48...57).contains($0) } }
    } catch let issue as UsageIssue { throw issue } catch CocoaError.fileReadNoPermission {
      throw UsageIssue.permission(.activity)
    } catch CocoaError.fileReadNoSuchFile {
      throw UsageIssue.missingActivityFolder
    } catch CocoaError.fileNoSuchFile { throw UsageIssue.missingActivityFolder } catch {
      throw UsageIssue.unsupported
    }
    guard !files.isEmpty else { throw UsageIssue.waiting }
    guard files.count <= 128, !ids.isEmpty, ids.count <= 5000 else { throw UsageIssue.unsupported }
    let result = try summarize(files, ids: ids)
    try Task.checkCancellation()
    guard try match(phone, saved: saved) == peer else { throw UsageIssue.mismatch }
    return result
  }

  private func summarize(_ files: [URL], ids: [String]) throws -> UsageResult {
    try Task.checkCancellation()
    let task = Process()
    let input = Pipe()
    let output = Pipe()
    task.executableURL = helper
    task.arguments = ["--summarize-stdin"]
    task.environment = [:]
    task.standardInput = input
    task.standardOutput = output
    task.standardError = FileHandle.nullDevice
    try task.run()
    let writer = input.fileHandleForWriting
    let timer = DispatchWorkItem { if task.isRunning { task.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timer)
    defer {
      timer.cancel()
      if task.isRunning { task.terminate() }
      try? writer.close()
      try? output.fileHandleForReading.close()
    }
    guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw UsageIssue.unsupported }
    func writeLength(_ length: Int) throws {
      var size = UInt32(length).littleEndian
      try withUnsafeBytes(of: &size) { try writer.write(contentsOf: $0) }
    }
    let names = try JSONEncoder().encode(ids)
    try writeLength(names.count)
    try writer.write(contentsOf: names)
    try writeLength(files.count)
    var budget = 128 * 1024 * 1024
    for file in files {
      try Task.checkCancellation()
      guard let before = try stamp(file, .activity), (32...32 * 1024 * 1024).contains(before.size),
        before.size <= budget
      else { throw UsageIssue.unsupported }
      budget -= Int(before.size)
      let fd = open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { throw UsageIssue.permission(.activity) }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? handle.close() }
      guard let data = try handle.read(upToCount: Int(before.size)), data.count == before.size,
        try stamp(file, .activity) == before
      else { throw UsageIssue.changing }
      try writeLength(data.count)
      try writer.write(contentsOf: data)
    }
    try writer.close()
    var data = Data()
    while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
      guard data.count + chunk.count <= 512 * 1024 else { throw UsageIssue.unsupported }
      data.append(chunk)
    }
    task.waitUntilExit()
    if task.terminationReason == .uncaughtSignal { throw UsageIssue.timeout }
    if task.terminationStatus == 20 { throw UsageIssue.noMatches }
    guard task.terminationStatus == 0 else { throw UsageIssue.unsupported }
    return try JSONDecoder().decode(UsageResult.self, from: data)
  }
}
