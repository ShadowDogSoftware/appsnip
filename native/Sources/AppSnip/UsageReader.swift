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
  case unavailable, waiting, ambiguous, mismatch, changing, unsupported, noMatches

  // Shown with the message, so a problem can be reported without sharing any data.
  var code: Int {
    switch self {
    case .savedConnection: 1
    case .permission: 2
    case .missingActivityFolder: 3
    case .unavailable: 4
    case .waiting: 5
    case .ambiguous: 6
    case .mismatch: 7
    case .changing: 8
    case .unsupported: 9
    case .noMatches: 10
    }
  }

  var message: String { "\(explanation) (ST-\(code))" }

  private var explanation: String {
    switch self {
    case .savedConnection:
      "AppSnip couldn’t access the saved connection in your Mac keychain. Review usage insights in Privacy or continue with storage only."
    case .permission(let folder):
      "macOS prevented access. Allow the suggested folder to \(folder.purpose), or continue without usage. This permission may cover other files in that folder."
    case .missingActivityFolder:
      "The synced activity folder isn’t available on this Mac. Don’t create it. Check that Screen Time on your Mac shows activity for this iPhone, then recheck after syncing."
    case .unavailable: "Reconnect the iPhone and run a new USB scan before setting up usage."
    case .waiting:
      "This Mac has no synced activity for this iPhone yet. Check that the iPhone appears in Screen Time on the Mac. Sync can take time."
    case .ambiguous:
      "Screen Time on this Mac lists the same device more than once, so AppSnip can’t tell which activity is right. Try again after syncing finishes."
    case .mismatch:
      "None of the devices in this Mac’s Screen Time could be this iPhone. Check that it shares activity with the same Apple Account."
    case .changing: "Sync data changed during the check. Try again in a moment."
    case .unsupported:
      "AppSnip couldn’t read this activity format. Storage analysis is still available."
    case .noMatches:
      "No activity was found for the apps in this scan. If you chose the wrong device, check again and pick another."
    }
  }
}

// A synced device that could be the scanned iPhone. The owner makes the final choice.
struct UsagePeer: Equatable, Identifiable {
  enum Evidence { case matches, differs, unknown }

  let id: String
  let link: String
  var name: String?
  var model = Evidence.unknown
  var nameMatch = Evidence.unknown
  var build = Evidence.unknown
  var lastSynced: Date?

  func isSameDevice(as other: UsagePeer) -> Bool { id == other.id && link == other.link }

  // More agreement first, then the most recent sync.
  fileprivate var rank: (Int, Date) {
    let evidence = [model, nameMatch, build]
    let score = evidence.filter { $0 == .matches }.count - evidence.filter { $0 == .differs }.count
    return (score, lastSynced ?? .distantPast)
  }
}

struct UsageResult {
  struct Focus: Equatable {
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
  // Devices that could be this phone, best match first. Never empty.
  func candidates(_ phone: PhoneHints, saved: UsageConnection?) throws -> [UsagePeer]
  func collect(_ phone: PhoneHints, peer: UsagePeer, ids: [String], saved: UsageConnection?) throws
    -> UsageResult
}

struct UsageReader: UsageReading {
  static let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library", isDirectory: true)
  let libraryURL: URL

  init(library: URL = UsageReader.library) { libraryURL = library }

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

  func candidates(_ phone: PhoneHints, saved: UsageConnection? = nil) throws -> [UsagePeer] {
    try retrying {
      let rows = try rows(
        .sync, "sync.db",
        """
        SELECT device_identifier, ids_device_identifier, name,
               CASE WHEN typeof(model)='text' THEN model END,
               CASE WHEN n=1 AND (ids_device_identifier IS NULL OR m=1) THEN 'unique' END
        FROM (SELECT device_identifier, ids_device_identifier, name, model, me, platform,
              count(*) OVER (PARTITION BY device_identifier COLLATE NOCASE) AS n,
              count(*) OVER (PARTITION BY ids_device_identifier COLLATE NOCASE) AS m FROM DevicePeer)
        WHERE me=0 AND platform=2 LIMIT 33
        """)
      guard !rows.isEmpty else { throw UsageIssue.waiting }
      var found = [UsagePeer]()
      var duplicated = false
      for row in rows {
        try Task.checkCancellation()
        guard let id = row[0], Self.isPlain(id), Self.isPlain(row[1] ?? "") else { continue }
        let link = row[1] ?? ""
        // The owner already confirmed this exact device, so only it counts.
        if let saved, !saved.matches(id: id, link: link) { continue }
        guard row[4] == "unique" else {
          duplicated = true
          continue
        }
        let model = try link.isEmpty ? nil : self.model(link: link)
        let peer = UsagePeer(
          id: id, link: link, name: row[2], model: compare(model, phone.product),
          nameMatch: compare(row[2], phone.name), build: compare(row[3], phone.build))
        if peer.model != .differs { found.append(peer) }
      }
      guard !found.isEmpty else { throw duplicated ? UsageIssue.ambiguous : .mismatch }
      if found.count > 1 {
        // Old devices linger in the list. Keep only those with activity to read.
        found = try found.compactMap { peer in
          var peer = peer
          guard let files = try activityFiles(peer), !files.isEmpty else { return nil }
          peer.lastSynced = files.compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
          }.max()
          return peer
        }
        guard !found.isEmpty else { throw UsageIssue.waiting }
      }
      return found.sorted { $0.rank > $1.rank }
    }
  }

  // Apple's sync writes to these files at any time.
  private func retrying<T>(_ work: () throws -> T) throws -> T {
    for _ in 0..<4 {
      do { return try work() } catch UsageIssue.changing { usleep(400_000) }
      try Task.checkCancellation()
    }
    return try work()
  }

  private static func isPlain(_ text: String) -> Bool {
    text.utf8.count <= 128
      && text.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
      }
  }

  private func compare(_ left: String?, _ right: String?) -> UsagePeer.Evidence {
    guard let left = left?.trimmingCharacters(in: .whitespacesAndNewlines), !left.isEmpty,
      let right = right?.trimmingCharacters(in: .whitespacesAndNewlines), !right.isEmpty
    else { return .unknown }
    return left == right ? .matches : .differs
  }

  // Unknown if the Mac hasn't linked this device to a model.
  private func model(link: String) throws -> String? {
    do {
      let rows = try rows(
        .models, "knowledgeC.db",
        """
        SELECT ZRAPPORTID, ZMODEL FROM ZSYNCPEER WHERE ZRAPPORTID = ? COLLATE NOCASE LIMIT 2
        """, key: link)
      return rows.count == 1 && rows[0][0] == link ? rows[0][1] : nil
    } catch UsageIssue.waiting {
      return nil
    }
  }

  // Nil if this device has no folder.
  private func activityFiles(_ peer: UsagePeer) throws -> [URL]? {
    let root = UsageFolder.activity.url(in: libraryURL)
    do {
      let found = try FileManager.default.contentsOfDirectory(atPath: root.path)
        .filter { $0.caseInsensitiveCompare(peer.id) == .orderedSame }
      guard !found.isEmpty else { return nil }
      guard found == [peer.id] else { throw UsageIssue.ambiguous }
      let folder = root.appendingPathComponent(peer.id, isDirectory: true)
      guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
        throw UsageIssue.unsupported
      }
      return try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
      )
      .filter { $0.lastPathComponent.utf8.allSatisfy { (48...57).contains($0) } }
    } catch let issue as UsageIssue { throw issue } catch CocoaError.fileReadNoPermission {
      throw UsageIssue.permission(.activity)
    } catch CocoaError.fileReadNoSuchFile {
      throw UsageIssue.missingActivityFolder
    } catch CocoaError.fileNoSuchFile { throw UsageIssue.missingActivityFolder } catch {
      throw UsageIssue.unsupported
    }
  }

  func collect(_ phone: PhoneHints, peer: UsagePeer, ids: [String], saved: UsageConnection? = nil)
    throws -> UsageResult
  {
    func check() throws {
      try Task.checkCancellation()
      guard try candidates(phone, saved: saved).contains(where: peer.isSameDevice) else {
        throw UsageIssue.mismatch
      }
    }
    try check()
    guard let files = try activityFiles(peer), !files.isEmpty else { throw UsageIssue.waiting }
    guard files.count <= 128, !ids.isEmpty, ids.count <= 5000 else { throw UsageIssue.unsupported }
    let result = try retrying { try summarize(files, ids: ids) }
    try check()
    return result
  }

  private func summarize(_ files: [URL], ids: [String]) throws -> UsageResult {
    var tally = try ActivityTally(ids: ids)
    var budget = 128 * 1024 * 1024
    var damaged = 0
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
      do { try tally.add([UInt8](data)) } catch { damaged += 1 }
    }
    // One bad file shouldn't hide a month of good ones, but all of them means a new format.
    guard damaged < files.count else { throw UsageIssue.unsupported }
    return try tally.result(damaged: damaged)
  }
}
