import AppKit

enum Page: String, CaseIterable, Identifiable {
  case connect, overview, suggestions, apps, protected, systemItems, review, history, privacy,
    agents
  var id: String { rawValue }
}

enum Source: String { case none, demo, usb }
enum Decision: String, CaseIterable {
  case remove, data, keep, unknown, checkAccess, sensitive, protected
}

// Assigned only to built-in fictional records, never decoded from a scan.
struct DemoEligibility: Hashable {
  enum Recovery: Hashable { case unknown, redownloadable, independentlyVerified }
  var personal: Bool
  var unmanaged: Bool
  var recovery: Recovery
  var noLongerNeeded: Bool
}

// What AppSnip refuses to delete, and what it only warns about.
enum DeletionRules {
  enum Restriction: String {
    case protected = "This app is protected."
    case identity = "iOS didn’t report this app’s full name and version."
    case size = "iOS didn’t report this app’s size."
  }

  static func restriction(for app: PhoneApp) -> Restriction? {
    guard app.canReviewStorage, !app.alwaysKept, app.removable != false else { return .protected }
    guard app.nameSource == .display, !app.name.isEmpty, InventoryReader.validID(app.id),
      app.version?.isEmpty == false, app.build?.isEmpty == false
    else { return .identity }
    guard let bytes = app.totalBytes, bytes > 0 else { return .size }
    return nil
  }

  // Worth a second look, but the owner's call.
  static func warnings(for app: PhoneApp) -> [String] {
    var result = [String]()
    if app.decision == .sensitive {
      result.append("May hold money, sign-in codes, records or messages")
    } else if app.decision == .checkAccess {
      result.append("May be your VPN or mail access")
    }
    if let days = app.activeDays, days > 0 {
      result.append("Used on \(days) of the last 30 days")
    }
    if let data = app.dataBytes, data >= 500_000_000 {
      result.append("Includes \(storageLabel(data)) of your data")
    }
    return result
  }
}

struct PhoneApp: Identifiable, Hashable {
  let id: String
  let name: String
  let version: String?
  let build: String?
  let appBytes: Int64?
  let dataBytes: Int64?
  var activeDays: Int?
  var daysAgo: Int?
  let category: String
  var decision: Decision
  var reason: String
  let symbol: String
  let removable: Bool?
  let isDemo: Bool
  var icon: NSImage?
  var isUSBUserApp = false
  var nameSource: NameSource = .display
  var alwaysKept = false
  var demoEligibility: DemoEligibility?

  enum NameSource { case display, bundle, identifier }

  var displayLabel: String {
    guard nameSource == .identifier else { return name }
    return id.split(separator: ".").last.map(String.init) ?? id
  }

  var versionLabel: String {
    let release = version.map { "v\($0)" } ?? "Version unknown"
    return release + (build.map { " (\($0))" } ?? "")
  }

  var totalBytes: Int64? {
    guard let appBytes, let dataBytes else { return nil }
    return appBytes + dataBytes
  }

  var isProtected: Bool {
    !isDemo || alwaysKept || decision == .protected || decision == .unknown
      || (decision == .remove && !canSelect)
  }
  var canReviewStorage: Bool {
    isUSBUserApp && !isDemo
      && (decision == .data || decision == .unknown || decision == .keep
        || needsCare)
  }
  // Deleting these can lock the owner out of something, so they need an extra confirmation.
  var needsCare: Bool { decision == .sensitive || decision == .checkAccess }
  // What a "Protected" label means to the owner: AppSnip won't delete it.
  var isBlocked: Bool { isUSBUserApp ? decision == .protected : isProtected }
  var large: Bool { max(appBytes ?? -1, dataBytes ?? -1) >= 500_000_000 }
  enum RemovalBlocker {
    case protected, readOnly, identity, installation, activity, measurement, ownership, management,
      recovery, intent, notSuggested
  }

  var removalBlocker: RemovalBlocker? {
    if alwaysKept || decision == .protected { return .protected }
    guard isDemo, !isUSBUserApp else { return .readOnly }
    guard nameSource == .display, !name.isEmpty, InventoryReader.validID(id),
      version?.isEmpty == false, build?.isEmpty == false
    else { return .identity }
    guard removable == true else { return .installation }
    guard activeDays == nil, daysAgo == nil else { return .activity }
    guard let appBytes, let dataBytes, appBytes >= 0, dataBytes >= 0,
      appBytes > 0 || dataBytes > 0
    else { return .measurement }
    guard let evidence = demoEligibility, evidence.personal else { return .ownership }
    guard evidence.unmanaged else { return .management }
    guard evidence.recovery != .unknown else { return .recovery }
    guard evidence.noLongerNeeded else { return .intent }
    return decision == .remove ? nil : .notSuggested
  }

  var canConfirmIntent: Bool { decision == .unknown && removalBlocker == .intent }
  var canSelect: Bool { removalBlocker == nil }
}

struct ActivitySummary: Codable, Equatable {
  var asOfUtcDay: Int?
  let indexedDays: Int
  let windowDays: Int
  let matchedDays: Int
  let observedApps: Int
  let skippedRecords: Int
  let unmatchedGains: Int

  var windowEnd: String {
    guard let asOfUtcDay else { return "Undated snapshot" }
    let end = Date(timeIntervalSinceReferenceDate: Double(asOfUtcDay) * 86_400)
    return end.formatted(.iso8601.year().month().day()) + " UTC"
  }
}

struct Receipt: Identifiable {
  enum Recheck { case listed, notListed }

  let id: UUID
  let date = Date()
  let before: Int
  let after: Int
  let removed: [PhoneApp]
  let refused: PhoneApp?
  let unverified: PhoneApp?
  let skipped: [PhoneApp]
  let message: String
  var recheck: Recheck?

  var verified: Bool { refused == nil && unverified == nil && skipped.isEmpty }
}

struct Inventory {
  var apps: [PhoneApp]
  let activity: ActivitySummary?
  var phone: PhoneHints?
  var usbTag: Data?
  var keepTag: Data?
  var inventoryTag: Data?
}

struct ScanChanges {
  struct ReviewedApp: Identifiable {
    enum Outcome: Equatable {
      case measured(Int64)
      case notListed, identityConflict, restricted, updated, unknownVersion, unknownSize
    }

    let id: String
    let name: String
    let before: Int64?
    let now: Int64?
    let outcome: Outcome
  }

  struct Entry: Identifiable {
    let id: String
    let name: String
    let version: String

    init(_ app: PhoneApp, previous: PhoneApp? = nil) {
      id = app.id
      name = app.displayLabel
      version = previous.map { "\($0.versionLabel) → \(app.versionLabel)" } ?? app.versionLabel
    }
  }

  var added = [Entry]()
  var absent = [Entry]()
  var updated = [Entry]()
  var unknown = [Entry]()
  var unchanged = [Entry]()
  private(set) var reviewed = [ReviewedApp]()

  init(
    previous: [PhoneApp], current: [PhoneApp], systemItems: [PhoneApp] = [],
    reviewedIDs: Set<String> = []
  ) {
    // Both snapshots have already passed duplicate and case-collision checks.
    var prior = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
    for app in current {
      guard let old = prior.removeValue(forKey: app.id) else {
        added.append(Entry(app))
        continue
      }
      if let v1 = old.version, let v2 = app.version, v1 != v2 {
        updated.append(Entry(app, previous: old))
      } else if let b1 = old.build, let b2 = app.build, b1 != b2 {
        updated.append(Entry(app, previous: old))
      } else if old.version == nil || app.version == nil || old.build == nil || app.build == nil {
        unknown.append(Entry(app, previous: old))
      } else {
        unchanged.append(Entry(app))
      }
    }
    absent = previous.filter { prior[$0.id] != nil }.map { Entry($0) }
    guard !reviewedIDs.isEmpty else { return }
    // A case-only or reclassified listing is not evidence that an app disappeared.
    let listings = Dictionary(grouping: current + systemItems) { $0.id.lowercased() }
    let updatedIDs = Set(updated.map(\.id))
    let unknownIDs = Set(unknown.map(\.id))
    for old in previous where reviewedIDs.contains(old.id) && old.canReviewStorage {
      let matches = listings[old.id.lowercased()] ?? []
      let outcome: ReviewedApp.Outcome
      var now: Int64?
      if matches.isEmpty {
        outcome = .notListed
      } else if matches.count != 1 || matches[0].id != old.id {
        outcome = .identityConflict
      } else if !matches[0].canReviewStorage {
        outcome = .restricted
      } else {
        now = matches[0].totalBytes
        if updatedIDs.contains(old.id) {
          outcome = .updated
        } else if unknownIDs.contains(old.id) {
          outcome = .unknownVersion
        } else if let before = old.totalBytes, let now {
          outcome = .measured(now - before)
        } else {
          outcome = .unknownSize
        }
      }
      reviewed.append(
        ReviewedApp(
          id: old.id, name: old.displayLabel, before: old.totalBytes, now: now, outcome: outcome))
    }
  }
}

struct PhoneHints: Decodable, Equatable {
  let product: String
  let build: String?
  let name: String?
  var osVersion: String?

  // Display only. Keep the original product code for exact Screen Time matching.
  var modelLabel: String {
    switch product {
    case "iPhone11,2": "iPhone XS"
    case "iPhone11,4", "iPhone11,6": "iPhone XS Max"
    case "iPhone11,8": "iPhone XR"
    case "iPhone12,1": "iPhone 11"
    case "iPhone12,3": "iPhone 11 Pro"
    case "iPhone12,5": "iPhone 11 Pro Max"
    case "iPhone12,8": "iPhone SE (2nd generation)"
    case "iPhone13,1": "iPhone 12 mini"
    case "iPhone13,2": "iPhone 12"
    case "iPhone13,3": "iPhone 12 Pro"
    case "iPhone13,4": "iPhone 12 Pro Max"
    case "iPhone14,2": "iPhone 13 Pro"
    case "iPhone14,3": "iPhone 13 Pro Max"
    case "iPhone14,4": "iPhone 13 mini"
    case "iPhone14,5": "iPhone 13"
    case "iPhone14,6": "iPhone SE (3rd generation)"
    case "iPhone14,7": "iPhone 14"
    case "iPhone14,8": "iPhone 14 Plus"
    case "iPhone15,2": "iPhone 14 Pro"
    case "iPhone15,3": "iPhone 14 Pro Max"
    case "iPhone15,4": "iPhone 15"
    case "iPhone15,5": "iPhone 15 Plus"
    case "iPhone16,1": "iPhone 15 Pro"
    case "iPhone16,2": "iPhone 15 Pro Max"
    case "iPhone17,1": "iPhone 16 Pro"
    case "iPhone17,2": "iPhone 16 Pro Max"
    case "iPhone17,3": "iPhone 16"
    case "iPhone17,4": "iPhone 16 Plus"
    case "iPhone17,5": "iPhone 16e"
    case "iPhone18,1": "iPhone 17 Pro"
    case "iPhone18,2": "iPhone 17 Pro Max"
    case "iPhone18,3": "iPhone 17"
    case "iPhone18,4": "iPhone Air"
    case "iPhone18,5": "iPhone 17e"
    case "iPhone19,2": "iPhone 18 Pro"
    case "iPhone19,3", "iPhone19,7": "iPhone 18 Pro Max"
    case "iPhone19,4": "iPhone Duo"
    default: product
    }
  }

  var displayName: String { name ?? modelLabel }

  var detail: String {
    let model = displayName == modelLabel ? nil : modelLabel
    let version = osVersion.map { "iOS \($0)" } ?? build.map { "Build \($0)" }
    return [model, version].compactMap { $0 }.joined(separator: " · ")
  }
}

struct DemoBackup: Equatable {
  let phoneID: String
  let completedAt: Date
  let successful: Bool
  let encrypted: Bool
  let includesLatestChanges: Bool
}

// The fictional phone can change before the app receives or records a reply.
@MainActor
final class DemoPhone {
  var apps = Demo.inventory.apps

  func read() -> DemoListing {
    DemoListing(phoneID: Demo.phoneID, complete: true, apps: apps)
  }

  func simulateStep(_ step: DemoStep) async throws -> DemoObservation {
    try await Task.sleep(for: .milliseconds(650))
    guard step.phoneID == Demo.phoneID, apps == step.inventory, step.target.canSelect,
      let index = apps.firstIndex(of: step.target)
    else { throw ScanError.untrusted }
    apps.remove(at: index)
    return DemoObservation(
      stepID: step.id, phoneID: Demo.phoneID, reply: .completed, complete: true, apps: apps)
  }
}

enum Demo {
  static let phoneID = "example.appsnip.demo-phone"

  // Only these built-in records can enter the in-memory removal simulator.
  static let inventory: Inventory = {
    func item(
      _ id: String, _ name: String, _ icon: String, _ category: String,
      _ mb: Int64?, _ data: Int64?, _ days: Int?, _ ago: Int?,
      _ decision: Decision, _ reason: String, evidence: DemoEligibility? = nil
    ) -> PhoneApp {
      PhoneApp(
        id: "example.appsnip.\(id)", name: name, version: "2.1", build: "42",
        appBytes: mb.map { $0 * 1_000_000 }, dataBytes: data.map { $0 * 1_000_000 },
        activeDays: days, daysAgo: ago, category: category, decision: decision,
        reason: reason, symbol: icon, removable: category != "System", isDemo: true,
        demoEligibility: evidence)
    }
    let restored = DemoEligibility(
      personal: true, unmanaged: true, recovery: .independentlyVerified, noLongerNeeded: true)
    let replaceable = DemoEligibility(
      personal: true, unmanaged: true, recovery: .redownloadable, noLongerNeeded: true)
    let rows = [
      item(
        "summit", "Summit Run", "mountain.2.fill", "Game", 2560, 240, nil, nil, .remove,
        "You marked the game finished. Saves are synced and recovery was confirmed.",
        evidence: restored),
      item(
        "prism", "Prism Studio", "triangle.fill", "Creative", 1270, 150, nil, nil, .remove,
        "You replaced this editor. All projects were exported and checked.", evidence: restored),
      item(
        "arcade", "Pocket Arcade", "gamecontroller.fill", "Game", 795, 45, nil, nil, .remove,
        "You marked this game as no longer needed. No unique local progress.", evidence: replaceable
      ),
      item(
        "stream", "Streamline", "play.rectangle.fill", "Media", 390, 4330, 17, 1, .data,
        "Keep the app. Check replaceable offline videos inside it."),
      item(
        "echo", "Echo Music", "music.note", "Media", 285, 2135, 22, 0, .data,
        "Review downloaded playlists. Offloading would keep this data."),
      item(
        "page", "Page Turn", "book.fill", "Media", 170, 1530, 6, 3, .data,
        "Review offline books. Keep personal notes and annotations."),
      item(
        "city", "City Atlas", "map.fill", "Travel", 820, 390, nil, nil, .protected,
        "Travel tools may be essential offline. No evidence of inactivity."),
      item(
        "sketch", "Sketch Loft", "pencil.tip", "Creative", 680, 380, nil, nil, .unknown,
        "Recovery of local sketches is uncertain. Check exports first."),
      item(
        "lumen", "Lumen", "sun.max.fill", "Creative", 240, 60, nil, nil, .unknown,
        "Personal app. No unique local data. Keep until you confirm you’re finished with it.",
        evidence: DemoEligibility(
          personal: true, unmanaged: true, recovery: .redownloadable,
          noLongerNeeded: false)),
      item(
        "drift", "Drift", "leaf.fill", "Other", nil, nil, nil, nil, .unknown,
        "No reliable measurements. Missing data is not inactivity."),
      item(
        "lens", "Studio Lens", "camera.fill", "Creative", 510, 110, 12, 2, .keep,
        "Recent activity observed. Keep installed."),
      item(
        "daybook", "Daybook", "calendar", "Other", 320, 110, 21, 1, .keep,
        "Frequent activity observed. Keep installed."),
      item(
        "skies", "Blue Skies", "cloud.fill", "Other", 130, 50, 9, 0, .keep,
        "Activity observed this week. Keep installed."),
      item(
        "bank", "Juniper Bank", "building.columns.fill", "Finance", 310, 40, 4, 3, .protected,
        "Alex always keeps this app."),
      item(
        "key", "Northstar ID", "key.fill", "Security", 110, 30, nil, nil, .protected,
        "Required for sign-in and account recovery."),
      item(
        "pulse", "Pulse Log", "heart.fill", "Health", 290, 250, 16, 1, .protected,
        "Health records and monitoring."),
      item(
        "relay", "Relay Work", "briefcase.fill", "Work", 430, 170, 10, 2, .protected,
        "Managed by your organization."),
      item(
        "bridge", "System Bridge", "gearshape.fill", "System", nil, nil, nil, nil, .protected,
        "System component. Not removable."),
    ]
    return Inventory(
      apps: rows,
      activity: ActivitySummary(
        indexedDays: 24, windowDays: 30, matchedDays: 23,
        observedApps: rows.filter { $0.activeDays != nil }.count, skippedRecords: 0,
        unmatchedGains: 12))
  }()
}
