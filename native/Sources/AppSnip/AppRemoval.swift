import CryptoKit
import Foundation

// The exact apps, phone and scan the owner is looking at.
struct RemovalPlan: Identifiable, Equatable {
  let id = UUID()
  let apps: [PhoneApp]
  let device: String
  let phoneTag: Data
  let inventoryTag: Data
  let created: ContinuousClock.Instant

  var needsCare: [PhoneApp] { apps.filter(\.needsCare) }
  var title: String { apps.count == 1 ? apps[0].displayLabel : "\(apps.count) apps" }
}

struct RemovalChecks: Equatable {
  var personal = false
  var backedUp = false
  var savedData = false
  var keepsAccess = false

  func complete(for plan: RemovalPlan) -> Bool {
    personal && backedUp && savedData && (keepsAccess || plan.needsCare.isEmpty)
  }
}

struct RemovalRecord: Codable, Identifiable, Equatable {
  enum Outcome: String, Codable { case started, removed, refused, unknown, notSent }

  let id: UUID
  let date: Date
  let device: String
  let name: String
  let appID: String
  let version: String
  let bytes: Int64?
  var outcome = Outcome.started
  var note = ""
  var availableBefore: Int64?
  var availableAfter: Int64?
  // Apps approved together. Missing in history saved by 0.3.0.
  var batch: UUID?
}

enum RemovalResult {
  // Nothing reached the phone.
  case notSent(ScanError)
  // A request was sent. A missing report means the result is unknown.
  case sent(RemovalReport?)
}

struct RemovalReport: Decodable {
  enum Reply: String, Decodable { case completed, refused, lost }
  let reply: Reply
  let listed: Bool?
  let othersUnchanged: Bool?
  let inventoryTag: Data?
  let availableBefore: Int64?
  let availableAfter: Int64?

  // iOS saying "complete" isn't enough. The app must be gone from a fresh list of the
  // same phone, and no other app may have changed.
  var outcome: (RemovalRecord.Outcome, String) {
    switch (reply, listed, othersUnchanged) {
    case (.completed, false, true): (.removed, "No longer listed in a fresh scan of this iPhone.")
    case (.refused, true, _): (.refused, "iOS declined the request. The app is still installed.")
    case (_, true, _): (.unknown, "The app was still listed when AppSnip checked.")
    case (_, false, true): (.unknown, "The app is no longer listed, but iOS’s reply was lost.")
    case (_, false, _): (.unknown, "The app is no longer listed, but other apps changed too.")
    case (_, nil, _): (.unknown, "AppSnip couldn’t read the app list after sending the request.")
    }
  }
}

enum AppRemover {
  static func request(_ app: PhoneApp, phone: Data, inventory: Data, key: SymmetricKey) -> Data {
    Data([app.needsCare ? 2 : 1]) + key.withUnsafeBytes { Data($0) } + phone + inventory
      + Data(app.id.utf8)
  }

  static func remove(_ request: Data, helpers: URL = HelperTool.directory) -> RemovalResult {
    do {
      return decode(
        try HelperTool.run(
          "AppSnipRemove", in: helpers, argument: "--approved", request: request, limit: 65536,
          timeout: 240))
    } catch {
      return .notSent(error as? ScanError ?? .unavailable)
    }
  }

  static func decode(_ output: HelperTool.Output) -> RemovalResult {
    let lines = output.bytes.split(separator: 10, omittingEmptySubsequences: false)
    // The helper prints this line before it sends anything.
    guard let first = lines.first, first.elementsEqual("sent".utf8) else {
      guard output.reason == .exit else { return .notSent(.unavailable) }
      switch output.status {
      case 30: return .notSent(.appsChanged)
      case 31: return .notSent(.appProtected)
      default: return .notSent(USBReader.failure(output.status))
      }
    }
    guard lines.count > 1 else { return .sent(nil) }
    return .sent(try? JSONDecoder().decode(RemovalReport.self, from: Data(lines[1])))
  }
}

protocol RemovalStore {
  func load() throws -> [RemovalRecord]
  func save(_ records: [RemovalRecord]) throws
}

struct LocalRemovalStore: RemovalStore {
  var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[
    0
  ].appendingPathComponent(LocalKeychainItem.servicePrefix, isDirectory: true)
  // Where builds before 0.6.0 kept the history.
  static let previousDirectory = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("com.shadowdog.appsnip.preview", isDirectory: true)
  var previous: URL?
  private var file: URL { directory.appendingPathComponent("removals.json") }

  func load() throws -> [RemovalRecord] {
    if let previous, !FileManager.default.fileExists(atPath: directory.path),
      FileManager.default.fileExists(atPath: previous.path)
    {
      try FileManager.default.moveItem(at: previous, to: directory)
    }
    guard FileManager.default.fileExists(atPath: file.path) else { return [] }
    return try JSONDecoder().decode([RemovalRecord].self, from: Data(contentsOf: file))
  }

  // The record must be on disk before a request is sent.
  func save(_ records: [RemovalRecord]) throws {
    let files = FileManager.default
    try files.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let draft = directory.appendingPathComponent("removals-\(UUID().uuidString).tmp")
    defer { try? files.removeItem(at: draft) }
    guard
      files.createFile(
        atPath: draft.path, contents: nil, attributes: [.posixPermissions: 0o600])
    else { throw CocoaError(.fileWriteUnknown) }
    let handle = try FileHandle(forWritingTo: draft)
    defer { try? handle.close() }
    try handle.write(contentsOf: JSONEncoder().encode(records))
    try handle.synchronize()
    guard rename(draft.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
}
