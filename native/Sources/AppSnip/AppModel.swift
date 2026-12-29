import AppKit
import Combine
import CryptoKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
  @Published var page: Page = .connect
  @Published var error: String?
  @Published private(set) var source: Source = .none
  @Published private(set) var deviceName = "No iPhone selected"
  @Published private(set) var apps: [PhoneApp] = []
  @Published private(set) var systemItems: [PhoneApp] = []
  @Published private(set) var storageReviewIDs: Set<String> = []
  @Published private(set) var keepsUnavailable = false
  @Published private(set) var selected: Set<String> = [] {
    didSet { invalidateReview() }
  }
  @Published private(set) var busy = false
  @Published private(set) var lastScan: Date?
  @Published private(set) var changes: ScanChanges?
  @Published private(set) var activity: ActivitySummary?
  @Published private(set) var journal: DemoJournal
  var receipts: [Receipt] { journal.receipts }
  var needsDemoRecheck: Bool { source == .demo && journal.pendingRecheck != nil }
  @Published var demoBackup: DemoBackup? {
    didSet { if oldValue != demoBackup { invalidateReview() } }
  }
  @Published private var ownerCheckTask: Task<Void, Never>?
  var checkingOwner: Bool { ownerCheckTask != nil }
  @Published private(set) var running = false
  @Published private(set) var completed = 0
  @Published private(set) var total = 0
  @Published private(set) var agentEnabled = false
  @Published private(set) var agentDraft = false
  @Published private(set) var draftIDs: Set<String> = []
  @Published private(set) var draftRevision = UUID()
  @Published private(set) var stale = false
  @Published private(set) var choosingDevice = false
  @Published private(set) var inFlight: String?
  @Published private(set) var usageStep: UsageStep?
  @Published private(set) var usageSkipped = false
  @Published private(set) var usageChecked: Date?
  @Published private(set) var hasSavedUsage: Bool
  @Published private(set) var reconnectingUsage = false
  @Published private(set) var reconnectIssue: UsageIssue?
  @Published private(set) var rememberedPhone = false
  @Published private(set) var removalPlan: RemovalPlan?
  @Published private(set) var removing: PhoneApp?
  @Published private(set) var removals = [RemovalRecord]()
  @Published private(set) var removalLogUnavailable = false
  @Published private(set) var needsRescan = false
  @Published private(set) var removalsDone = 0
  @Published private(set) var removalsTotal = 0
  @Published private(set) var stoppingRemoval = false
  @Published private(set) var removalNote: String?

  enum UsageStep: Equatable {
    case setup, checking
    case choose([UsagePeer])
    case confirm(UsagePeer)
    case reading
    case issue(UsageIssue)
  }

  var selectedApps: [PhoneApp] { apps.filter { $0.canSelect && selected.contains($0.id) } }
  private var canEditDemo: Bool { source == .demo && !busy && !running && !needsDemoRecheck }
  var canReview: Bool { canEditDemo && !selectedApps.isEmpty }
  private var reviewRevision = UUID()
  var demoReview: DemoReview? {
    guard canReview, let lastScan, let demoBackup else { return nil }
    return DemoReview(
      id: reviewRevision, phoneID: Demo.phoneID, device: deviceName, apps: selectedApps,
      inventory: demoApps, scan: lastScan, backup: demoBackup)
  }
  var storageReviewApps: [PhoneApp] {
    guard source == .usb, !stale else { return [] }
    return apps.filter { $0.canReviewStorage && storageReviewIDs.contains($0.id) }
      .sorted(by: AppFilters().ordered)
  }

  var deletableApps: [PhoneApp] {
    guard canEditUSBReview else { return [] }
    return storageReviewApps.filter { DeletionRules.restriction(for: $0) == nil }
  }

  var firstSuggestion: Decision {
    if source == .demo { return .remove }
    if apps.contains(where: { $0.decision == .data }) { return .data }
    if apps.contains(where: { $0.decision == .unknown }) { return .unknown }
    if apps.contains(where: { $0.decision == .checkAccess }) { return .checkAccess }
    return .keep
  }
  var agentPath: String {
    Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AppSnipAgent").path
  }

  private static let reviewLifetime: Duration = .seconds(1800)
  private let now: () -> ContinuousClock.Instant
  private let wallNow: () -> Date
  private var selectionStarted: ContinuousClock.Instant?
  private var draftDeadline: ContinuousClock.Instant?
  private var draftExpiry: Task<Void, Never>?
  private let checkOwner: @MainActor (Int) async -> OwnerCheck
  private let demoPhone = DemoPhone()
  private let readDemo: @MainActor () throws -> DemoListing
  private let simulateStep: @MainActor (DemoStep) async throws -> DemoObservation
  private var stopRequested = false
  private var demoApps = Demo.inventory.apps
  private var generation = UUID()
  private var didStart = false
  private var agent: AgentBridge?
  @Published private(set) var agentRequest: AgentBridge.Client?
  @Published private(set) var allowedAgents = [AgentBridge.Client]()
  private var deniedAgents = Set<String>()
  let findAgentHost: (pid_t) -> AgentHost?
  private let readUSB: @Sendable (Data) throws -> Inventory
  private var usbKey = SymmetricKey(size: .bits256)
  private let reader: any UsageReading
  private let connectionStore: (any UsageConnectionStore)?
  private var savedConnections = [UsageConnection]()
  // The one for the scanned iPhone.
  private var savedConnection: UsageConnection? {
    scan?.usbTag.flatMap { tag in savedConnections.first { $0.tag == tag } }
  }
  // False once the saved device turns out to be gone, so the owner can choose again.
  private var usesSavedDevice = false
  private var scan: Inventory?
  private var sessionKeeps = Set<String>()
  private let keepStore: (any KeepStore)?
  private var keepRules = KeepRules()
  var canSaveKeeps: Bool { keepStore != nil && !keepsUnavailable && scan?.keepTag?.count == 32 }
  var deviceDetail: String { scan?.phone?.detail ?? "" }
  var phoneModel: String? { scan?.phone?.modelLabel }
  private var usageTask: Task<Void, Never>?
  private var access = [URL]()
  private let removalStore: (any RemovalStore)?
  private let authorizeRemoval: @MainActor (String) async -> OwnerCheck
  private let removeApp: @Sendable (Data) -> RemovalResult
  init(
    readUSB: @escaping @Sendable (Data) throws -> Inventory = { try USBReader.scan($0) },
    reader: any UsageReading = UsageReader(),
    connectionStore: (any UsageConnectionStore)? = nil,
    keepStore: (any KeepStore)? = nil,
    now: @escaping () -> ContinuousClock.Instant = { .now },
    wallNow: @escaping () -> Date = { Date() },
    journal: DemoJournal = DemoJournal(),
    checkOwner: @escaping @MainActor (Int) async -> OwnerCheck = OwnerCheck.evaluate,
    readDemo: (@MainActor () throws -> DemoListing)? = nil,
    simulateStep: (@MainActor (DemoStep) async throws -> DemoObservation)? = nil,
    removalStore: (any RemovalStore)? = nil,
    authorizeRemoval: @escaping @MainActor (String) async -> OwnerCheck = {
      await OwnerCheck.evaluate(reason: $0)
    },
    removeApp: @escaping @Sendable (Data) -> RemovalResult = { AppRemover.remove($0) },
    findAgentHost: @escaping (pid_t) -> AgentHost? = AgentHost.find
  ) {
    self.findAgentHost = findAgentHost
    self.removalStore = removalStore
    self.authorizeRemoval = authorizeRemoval
    self.removeApp = removeApp
    self.readUSB = readUSB
    self.reader = reader
    self.connectionStore = connectionStore
    self.keepStore = keepStore
    self.hasSavedUsage = connectionStore?.enabled == true
    self.now = now
    self.wallNow = wallNow
    self.journal = journal
    self.checkOwner = checkOwner
    self.readDemo = readDemo ?? demoPhone.read
    self.simulateStep = simulateStep ?? demoPhone.simulateStep
    if let removalStore {
      do {
        removals = try removalStore.load().map { record in
          guard record.outcome == .started else { return record }
          var record = record
          record.outcome = .unknown
          record.note = "AppSnip closed before it could check the result. It won’t try again."
          return record
        }
      } catch {
        removalLogUnavailable = true
      }
    }
  }

  func startIfRequested() {
    guard !didStart else { return }
    didStart = true
    if CommandLine.arguments.contains("--demo") { loadDemo() }
  }

  func loadDemo() {
    guard !running && !busy else { return }
    disconnect()
    demoBackup = DemoBackup(
      phoneID: Demo.phoneID, completedAt: wallNow().addingTimeInterval(-3600),
      successful: true, encrypted: true, includesLatestChanges: true)
    accept(Demo.inventory, from: .demo)
  }

  func scanUSB() {
    guard !busy, source == .none || choosingDevice else { return }
    choosingDevice = false
    let previous = scan?.usbTag
    let previousKeepTag = keepsUnavailable ? nil : scan?.keepTag
    if previous == nil { hasSavedUsage = connectionStore?.enabled == true }
    if previous == nil, let connectionStore, hasSavedUsage {
      do {
        savedConnections = try connectionStore.load()
        if let key = savedConnections.first?.key { usbKey = SymmetricKey(data: key) }
        reconnectIssue = nil
      } catch {
        savedConnections = []
        reconnectIssue = .savedConnection
      }
    }
    if let keepStore {
      do {
        if let saved = try keepStore.load() {
          guard saved.isValid, keepRules.isEmpty || keepRules.key == saved.key else {
            throw ScanError.untrusted
          }
          keepRules = saved
        } else if !keepRules.isEmpty {
          throw ScanError.untrusted
        }
        keepsUnavailable = false
      } catch {
        keepsUnavailable = true
      }
    }
    let request =
      Data([1]) + usbKey.withUnsafeBytes { Data($0) } + keepRules.key + (previous ?? Data())
    let requiresKeepTag = keepStore != nil
    begin(.usb) { [readUSB] in
      let result = try readUSB(request)
      guard let tag = result.usbTag, tag.count == 32 else { throw ScanError.phoneMismatch }
      if let previous, previous != tag { throw ScanError.differentPhone }
      if requiresKeepTag && result.keepTag?.count != 32 { throw ScanError.phoneMismatch }
      if let previousKeepTag, previousKeepTag != result.keepTag { throw ScanError.phoneMismatch }
      return result
    }
  }

  func switchPhone() {
    guard choosingDevice, source == .usb, !busy, !running else { return }
    disconnect()
    scanUSB()
  }

  func cancelDeviceChoice() {
    choosingDevice = false
    if page != .review { page = .overview }
  }

  private func begin(_ newSource: Source, read: @escaping @Sendable () throws -> Inventory) {
    guard !running && !busy else { return }
    let reviewedIDs =
      newSource == .usb && source == .usb && !stale && !keepsUnavailable
      ? storageReviewIDs : []
    let showReview = page == .review && !reviewedIDs.isEmpty
    // An interrupted deletion shouldn't cost the owner their list. It still needs a new approval.
    let unfinished = newSource == .usb && needsRescan ? storageReviewIDs : []
    cancelRemoval()
    if scan != nil { resetUsage() }
    changes = nil
    clearStorageReview()
    selected.removeAll()
    selectionStarted = nil
    setAgentEnabled(false)
    error = nil
    busy = true
    let token = generation
    Task {
      let result = await Task.detached(priority: .userInitiated) { Result { try read() } }.value
      guard generation == token else { return }
      busy = false
      switch result {
      case .success(let inventory):
        journal.clear()
        accept(inventory, from: newSource, reviewedIDs: reviewedIDs)
        if showReview, changes?.reviewed.isEmpty == false { page = .review }
        if !unfinished.isEmpty {
          storageReviewIDs = Set(
            apps.filter { $0.canReviewStorage && unfinished.contains($0.id) }.map(\.id))
          page = .review
        }
      case .failure(let problem):
        stale = source != .none && source != .demo
        storageReviewIDs = unfinished
        error = (problem as? ScanError ?? .unavailable).localizedDescription
      }
    }
  }

  private func accept(_ inventory: Inventory, from origin: Source, reviewedIDs: Set<String> = []) {
    stale = false
    needsRescan = false
    if origin != .demo { demoBackup = nil }
    choosingDevice = false
    source = origin
    switch origin {
    case .demo: deviceName = "Alex’s iPhone"
    case .usb: deviceName = inventory.phone?.displayName ?? "Wired iPhone"
    case .none: deviceName = "No iPhone selected"
    }
    if origin == .usb {
      apps = inventory.apps.filter(\.isUSBUserApp).map {
        applyingKeep($0, phone: inventory.keepTag)
      }
      systemItems = inventory.apps.filter { !$0.isUSBUserApp }
      changes = scan.map {
        ScanChanges(
          previous: $0.apps, current: apps, systemItems: systemItems, reviewedIDs: reviewedIDs)
      }
      scan = Inventory(
        apps: apps, activity: nil, phone: inventory.phone, usbTag: inventory.usbTag,
        keepTag: inventory.keepTag, inventoryTag: inventory.inventoryTag)
    } else {
      scan = nil
      sessionKeeps.removeAll()
      keepRules = KeepRules()
      keepsUnavailable = false
      changes = nil
      savedConnections = []
      rememberedPhone = false
      reconnectIssue = nil
      usbKey = SymmetricKey(size: .bits256)
      apps = inventory.apps
      systemItems = []
    }
    activity = inventory.activity
    lastScan = Date()
    page = .overview
    if origin == .usb {
      rememberedPhone = savedConnection != nil
      if !usageSkipped, reconnectIssue == nil, let savedConnection {
        matchUsage(saved: savedConnection, quietly: true)
      }
    }
  }

  func disconnect() {
    guard !running, removing == nil else { return }
    demoApps = Demo.inventory.apps
    demoPhone.apps = demoApps
    demoBackup = nil
    resetUsage()
    usageSkipped = false
    scan = nil
    sessionKeeps.removeAll()
    keepRules = KeepRules()
    keepsUnavailable = false
    clearStorageReview()
    changes = nil
    savedConnections = []
    rememberedPhone = false
    reconnectIssue = nil
    usbKey = SymmetricKey(size: .bits256)
    generation = UUID()
    setAgentEnabled(false)
    selected.removeAll()
    selectionStarted = nil
    source = .none
    stale = false
    needsRescan = false
    removalPlan = nil
    choosingDevice = false
    deviceName = "No iPhone selected"
    apps = []
    systemItems = []
    lastScan = nil
    activity = nil
    journal.clear()
    busy = false
    completed = 0
    total = 0
    page = .connect
  }

  func refresh() {
    guard !running && !busy else { return }
    switch source {
    case .usb:
      // USB sessions do not persist hardware identifiers. Require a fresh device choice.
      choosingDevice = true
    case .demo:
      guard !needsDemoRecheck else {
        page = .history
        return
      }
      selected.removeAll()
      selectionStarted = nil
      invalidateDrafts()
      accept(Inventory(apps: demoApps, activity: Demo.inventory.activity), from: .demo)
    case .none: page = .connect
    }
  }

  func startUsage() {
    guard source == .usb, !busy, !running, !reconnectingUsage, usageStep == nil else { return }
    reconnectIssue = nil
    if let savedConnection {
      // The owner already chose a device for this iPhone. Only ask about what's in the way.
      usesSavedDevice = true
      matchUsage(saved: savedConnection, quietly: usageChecked != nil)
      return
    }
    usesSavedDevice = false
    usageStep = .setup
  }

  func skipUsage() {
    usageSkipped = true
    finishUsageRequest()
  }

  func cancelUsage() {
    guard usageStep != nil else { return }
    skipUsage()
  }

  private func finishUsageRequest() {
    usageTask?.cancel()
    usageTask = nil
    reconnectingUsage = false
    usageStep = nil
    for url in access { url.stopAccessingSecurityScopedResource() }
    access.removeAll()
  }

  func clearUsage() {
    if rememberedPhone {
      forgetUsage()
      return
    }
    usageSkipped = true
    reconnectIssue = nil
    resetUsage()
  }

  // Forgets the scanned iPhone, or every remembered one if it isn't among them.
  func forgetUsage() {
    guard let connectionStore, hasSavedUsage else { return }
    let kept = savedConnection.map { saved in savedConnections.filter { $0 != saved } } ?? []
    if rememberedPhone {
      usageSkipped = true
      resetUsage()
    }
    savedConnections = kept
    rememberedPhone = false
    reconnectIssue = nil
    do {
      try connectionStore.save(kept)
    } catch {
      self.error =
        "AppSnip couldn’t update the remembered iPhones in the Mac keychain. Try again."
    }
    hasSavedUsage = connectionStore.enabled
  }

  private func resetUsage() {
    finishUsageRequest()
    if let scan {
      apps = scan.apps
      activity = nil
    }
    usageChecked = nil
  }

  func authorize(_ folder: UsageFolder) {
    guard usageStep == .issue(.permission(folder)) else { return }
    let target = folder.url(in: UsageReader.library)
    let panel = NSOpenPanel()
    panel.title = "Allow access to \(folder.folderName)"
    panel.prompt = "Allow folder"
    panel.message =
      "If “\(folder.folderName)” is the current folder, click Allow folder without selecting anything inside. Otherwise press ⇧⌘G and go to \(folder.displayPath). Cancel if it isn’t available."
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = false
    panel.showsHiddenFiles = true
    panel.resolvesAliases = false
    panel.allowsMultipleSelection = false
    panel.directoryURL = target
    guard panel.runModal() == .OK, let chosen = panel.url else { return }
    guard chosen.standardizedFileURL.path == target.standardizedFileURL.path else {
      error = "Only the suggested folder is supported. No other folder was read."
      return
    }
    if chosen.startAccessingSecurityScopedResource() { access.append(chosen) }
    checkUsage()
  }

  func checkUsage() {
    switch usageStep {
    case .setup, .issue: break
    default: return
    }
    matchUsage(saved: usesSavedDevice ? savedConnection : nil, quietly: false)
  }

  private func usageFailed(_ issue: UsageIssue) {
    if reconnectingUsage {
      finishUsageRequest()
      reconnectIssue = issue
    } else {
      if issue == .mismatch || issue == .ambiguous { usesSavedDevice = false }
      usageStep = .issue(issue)
    }
  }

  // Quietly means without the setup window, for a remembered iPhone.
  private func matchUsage(saved: UsageConnection?, quietly: Bool) {
    reconnectingUsage = quietly
    guard !stale, let scan, let phone = scan.phone, !scan.apps.isEmpty,
      saved == nil || saved?.tag == scan.usbTag
    else {
      usageFailed(.unavailable)
      return
    }
    apps = scan.apps
    activity = nil
    usageChecked = nil
    if !reconnectingUsage { usageStep = .checking }
    let service = reader
    usageTask = Task {
      guard !Task.isCancelled else { return }
      let work = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        return try service.candidates(phone, saved: saved)
      }
      let result = await withTaskCancellationHandler {
        await work.result
      } onCancel: {
        work.cancel()
      }
      guard !Task.isCancelled else { return }
      switch result {
      case .success(let peers):
        if let saved {
          guard let peer = peers.first, saved.matches(id: peer.id, link: peer.link) else {
            usageFailed(.mismatch)
            return
          }
          if !quietly { usageStep = .reading }
          readUsage(peer, scan: scan, phone: phone, remember: false, saved: saved)
        } else {
          usageStep = peers.count == 1 ? .confirm(peers[0]) : .choose(peers)
        }
      case .failure(let issue):
        usageFailed(issue as? UsageIssue ?? .unsupported)
      }
    }
  }

  func chooseUsage(_ peer: UsagePeer) {
    guard case .choose(let peers) = usageStep, peers.contains(peer) else { return }
    usageStep = .confirm(peer)
  }

  func confirmUsage(remember: Bool = false) {
    guard case .confirm(let peer) = usageStep, let scan, let phone = scan.phone,
      !stale, source == .usb
    else { return }
    usageStep = .reading
    readUsage(peer, scan: scan, phone: phone, remember: remember, saved: nil)
  }

  private func readUsage(
    _ peer: UsagePeer, scan: Inventory, phone: PhoneHints, remember: Bool, saved: UsageConnection?
  ) {
    let automatic = reconnectingUsage
    let ids = scan.apps.map(\.id)
    let service = reader
    usageTask = Task {
      guard !Task.isCancelled else { return }
      let work = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        return try service.collect(phone, peer: peer, ids: ids, saved: saved)
      }
      let result = await withTaskCancellationHandler {
        await work.result
      } onCancel: {
        work.cancel()
      }
      guard !Task.isCancelled, automatic ? reconnectingUsage : usageStep == .reading else { return }
      do {
        let data = try result.get()
        apps = try data.applying(to: scan.apps)
        activity = data.summary
        usageChecked = Date()
        usageSkipped = false
        if remember, let tag = scan.usbTag, let connectionStore {
          let connection = UsageConnection(
            key: usbKey.withUnsafeBytes { Data($0) }, tag: tag, peer: peer)
          do {
            let connections = savedConnections.remembering(connection)
            try connectionStore.save(connections)
            savedConnections = connections
            hasSavedUsage = true
            rememberedPhone = true
          } catch {
            self.error =
              "Insights loaded for this scan, but AppSnip couldn’t remember this iPhone in the Mac keychain."
          }
        }
        finishUsageRequest()
        if !automatic { page = .overview }
      } catch {
        usageFailed(error as? UsageIssue ?? .unsupported)
      }
    }
  }

  var canEditUSBReview: Bool {
    source == .usb && !stale && !needsRescan && !busy && !choosingDevice && !keepsUnavailable
      && !reconnectingUsage && usageStep == nil && scan?.usbTag?.count == 32
  }

  // MARK: Removal

  var canRemove: Bool {
    removalStore != nil && !removalLogUnavailable && removing == nil
      && scan?.inventoryTag?.count == 32 && !deletableApps.isEmpty
  }

  func planRemoval() {
    guard canRemove, !checkingOwner, let phone = scan?.usbTag, let inventory = scan?.inventoryTag
    else { return }
    removalPlan = RemovalPlan(
      apps: deletableApps, device: deviceName, phoneTag: phone, inventoryTag: inventory,
      created: now())
  }

  func cancelRemoval() {
    cancelOwnerCheck()
    removalPlan = nil
  }

  private func isCurrent(_ plan: RemovalPlan) -> Bool {
    removalPlan == plan && canRemove && plan.apps == deletableApps
      && scan?.usbTag == plan.phoneTag && scan?.inventoryTag == plan.inventoryTag
      && !expired(plan)
  }

  private func expired(_ plan: RemovalPlan) -> Bool {
    plan.created.duration(to: now()) >= Self.reviewLifetime
  }

  func confirmRemoval(_ plan: RemovalPlan, checks: RemovalChecks) {
    guard checks.complete(for: plan), !checkingOwner else { return }
    guard isCurrent(plan) else {
      cancelRemoval()
      error = "This list is out of date. Nothing was deleted. Open it again to continue."
      return
    }
    let reason = "delete \(plan.title) and all their data from \(plan.device)"
    ownerCheckTask = Task { [weak self, authorizeRemoval] in
      guard !Task.isCancelled else { return }
      let result = await authorizeRemoval(reason)
      // A cancelled prompt can finish after the sheet has closed.
      guard !Task.isCancelled, let self else { return }
      self.ownerCheckTask = nil
      let current = self.isCurrent(plan)
      self.removalPlan = nil
      guard result == .verified, current else {
        self.error =
          result == .verified
          ? "This list is out of date. Nothing was deleted. Open it again to continue."
          : "Mac authentication didn’t finish. Nothing was deleted."
        return
      }
      self.startRemoval(plan)
    }
  }

  func stopRemoval() { stoppingRemoval = true }

  private func startRemoval(_ plan: RemovalPlan) {
    removalsDone = 0
    removalsTotal = plan.apps.count
    removalNote = nil
    stoppingRemoval = false
    removing = plan.apps[0]
    busy = true
    Task {
      var inventory = plan.inventoryTag
      var attempted = 0
      // One app at a time. Each request is checked against the list left by the last one.
      for app in plan.apps {
        guard !stoppingRemoval, !expired(plan) else { break }
        removing = app
        guard let record = recordStart(app, plan: plan) else { break }
        attempted += 1
        let request = AppRemover.request(
          app, phone: plan.phoneTag, inventory: inventory, key: usbKey)
        let result = await Task.detached(priority: .userInitiated) { [removeApp] in
          removeApp(request)
        }.value
        guard let next = recordResult(record, app: app, result: result) else { break }
        inventory = next
        removalsDone += 1
      }
      let left = plan.apps.count - attempted
      if left > 0 {
        removalNote =
          "Stopped early. \(left) \(left == 1 ? "app wasn’t" : "apps weren’t") touched and \(left == 1 ? "is" : "are") still in Storage Review."
      }
      removing = nil
      busy = false
      page = .history
    }
  }

  private func recordStart(_ app: PhoneApp, plan: RemovalPlan) -> RemovalRecord? {
    let record = RemovalRecord(
      id: UUID(), date: wallNow(), device: plan.device, name: app.displayLabel, appID: app.id,
      version: app.versionLabel, bytes: app.totalBytes, batch: plan.id)
    do {
      try removalStore?.save([record] + removals)
    } catch {
      self.error = "AppSnip couldn’t save a record of the next deletion, so it stopped."
      return nil
    }
    removals.insert(record, at: 0)
    return record
  }

  // Returns the tag for the next request, or nil when the run must end.
  private func recordResult(_ record: RemovalRecord, app: PhoneApp, result: RemovalResult) -> Data?
  {
    var record = record
    var next: Data?
    switch result {
    case .notSent(let problem):
      record.outcome = .notSent
      record.note = problem.localizedDescription
      needsRescan = [.appsChanged, .appProtected, .differentPhone].contains(problem)
    case .sent(let report):
      (record.outcome, record.note) =
        report?.outcome ?? (.unknown, "AppSnip lost track of the request after sending it.")
      record.availableBefore = report?.availableBefore
      record.availableAfter = report?.availableAfter
      if record.outcome == .removed {
        apps.removeAll { $0.id == app.id }
        scan?.apps.removeAll { $0.id == app.id }
        storageReviewIDs.remove(app.id)
        draftIDs.remove(app.id)
        if draftIDs.isEmpty { agentDraft = false }
        changes = nil
        if let tag = report?.inventoryTag, tag.count == 32 {
          scan?.inventoryTag = tag
          next = tag
        }
      }
      // iOS declined this one and nothing changed, so the rest of the list still holds.
      if record.outcome == .refused, report?.othersUnchanged == true { next = scan?.inventoryTag }
      needsRescan = next == nil && record.outcome != .refused
    }
    if let index = removals.firstIndex(where: { $0.id == record.id }) { removals[index] = record }
    do {
      try removalStore?.save(removals)
    } catch {
      self.error = "The result is shown in History, but AppSnip couldn’t save it on this Mac."
      return nil
    }
    return next
  }

  func clearRemovalHistory() {
    guard removing == nil, let removalStore else { return }
    do {
      try removalStore.save([])
      removals = []
      removalNote = nil
      removalLogUnavailable = false
    } catch {
      self.error = "AppSnip couldn’t clear the deletion history."
    }
  }

  // USB review is an inspection list. It never supplies IDs to demo sign-off.
  func toggleStorageReview(_ app: PhoneApp) {
    guard source == .usb, !stale, !busy, !choosingDevice, app.canReviewStorage,
      apps.contains(app)
    else { return }
    if storageReviewIDs.remove(app.id) == nil { storageReviewIDs.insert(app.id) }
  }

  func clearStorageReview() {
    storageReviewIDs.removeAll()
  }

  private func applyingKeep(_ app: PhoneApp, phone: Data?) -> PhoneApp {
    guard app.canReviewStorage || app.alwaysKept else { return app }
    var kept = app
    kept.alwaysKept = false
    if keepsUnavailable {
      kept.reason = "Saved keeps could not be checked. This app stays protected."
    } else if let phone, !keepRules.isEmpty, let match = keepRules.match(app.id, phone: phone) {
      kept.alwaysKept = match == .exact
      kept.reason =
        kept.alwaysKept
        ? "You chose Always Keep for this app on this iPhone."
        : "This app ID differs only in capitalization from a saved keep. It stays protected."
    } else if sessionKeeps.contains(app.id) {
      kept.reason = "You chose to keep this app until you disconnect or switch iPhones."
    } else {
      return app
    }
    kept.decision = .protected
    return kept
  }

  enum KeepChoice { case connection, always, forget }

  func setKeep(_ choice: KeepChoice, for app: PhoneApp) {
    guard source == .usb, !stale, !busy, !choosingDevice, !reconnectingUsage, usageStep == nil,
      choice == .forget ? app.alwaysKept : app.canReviewStorage,
      let index = apps.firstIndex(of: app), var snapshot = scan,
      let original = snapshot.apps.firstIndex(where: { $0.id == app.id })
    else { return }
    if choice != .connection {
      guard canSaveKeeps, let keepStore, let phone = snapshot.keepTag else {
        error = "Always Keep is unavailable. Refresh the scan and try again."
        return
      }
      var updated = keepRules
      do {
        try updated.set(app.id, phone: phone, remembered: choice == .always)
        try keepStore.save(updated, replacing: keepRules)
        keepRules = updated
      } catch {
        self.error =
          "Always Keep wasn’t changed. Check your Mac keychain and refresh before trying again."
        return
      }
    }
    if choice != .always { sessionKeeps.insert(app.id) }
    apps[index] = applyingKeep(app, phone: snapshot.keepTag)
    snapshot.apps[original] = applyingKeep(snapshot.apps[original], phone: snapshot.keepTag)
    scan = snapshot
    storageReviewIDs.remove(app.id)
    if !apps.contains(where: { $0.decision != .protected }), page == .suggestions {
      page = .protected
    }
  }

  func toggle(_ app: PhoneApp) {
    guard canEditDemo, app.canSelect, apps.contains(app) else { return }
    if selected.isEmpty { selectionStarted = now() }
    if !selected.insert(app.id).inserted { selected.remove(app.id) }
    if selected.isEmpty { selectionStarted = nil }
  }

  func keep(_ app: PhoneApp) {
    guard canEditDemo, app.canSelect, let index = demoApps.firstIndex(of: app) else {
      return
    }
    demoApps[index].decision = .protected
    demoApps[index].alwaysKept = true
    demoApps[index].reason = "You chose Always Keep in this demo."
    demoPhone.apps = demoApps
    apps = demoApps
    selected.removeAll()
    selectionStarted = nil
    invalidateDrafts()
  }

  func confirmIntent(_ app: PhoneApp) {
    guard canEditDemo, app.canConfirmIntent,
      let index = demoApps.firstIndex(of: app)
    else { return }
    demoApps[index].demoEligibility?.noLongerNeeded = true
    demoApps[index].decision = .remove
    demoApps[index].reason = "You no longer need this app. Recovery checked; no unique local data."
    demoPhone.apps = demoApps
    apps = demoApps
    selected.removeAll()
    selectionStarted = nil
    invalidateDrafts()
    page = .overview
  }

  func cancelReview() {
    guard !running else { return }
    selected.removeAll()
    selectionStarted = nil
    invalidateDrafts()
    page = .suggestions
  }

  func backupIssue(for reviewed: DemoBackup?) -> String? {
    guard let current = demoBackup else { return "No demo backup is available." }
    guard let reviewed else { return "Confirm the demo backup before continuing." }
    guard current == reviewed else { return "The demo backup changed. Review the selection again." }
    guard current.phoneID == Demo.phoneID else { return "This backup belongs to another phone." }
    guard current.successful else { return "The demo backup did not finish successfully." }
    guard current.encrypted else { return "The demo backup is not encrypted." }
    guard current.includesLatestChanges else {
      return "The demo backup does not include the latest important changes."
    }
    let age = wallNow().timeIntervalSince(current.completedAt)
    guard age.isFinite, age >= 0 else { return "The demo backup time is invalid or in the future." }
    guard age < 86_400 else { return "The demo backup is at least 24 hours old." }
    return nil
  }

  private func invalidateReview() {
    cancelOwnerCheck()
    reviewRevision = UUID()
  }

  func cancelOwnerCheck() {
    guard let ownerCheckTask else { return }
    ownerCheckTask.cancel()
    self.ownerCheckTask = nil
  }

  private func validatedReview(review: DemoReview?, loss: Bool, recovered: Set<String>)
    -> (DemoReview, ContinuousClock.Instant)?
  {
    guard canReview, loss, recovered == selected, selectedApps.count == selected.count,
      let started = selectionStarted, started.duration(to: now()) < Self.reviewLifetime,
      apps == demoApps
    else {
      error = "Review the exact selection and all recovery checks again. Nothing was changed."
      cancelReview()
      return nil
    }
    if let issue = backupIssue(for: review?.backup) {
      error = "\(issue) Nothing was changed."
      cancelReview()
      return nil
    }
    guard let review, review == demoReview else {
      error = "The demo review changed. Check the selection again."
      cancelReview()
      return nil
    }
    return (review, started)
  }

  func simulateRemoval(
    review: DemoReview?, loss: Bool, recovered: Set<String>, verifyOwner: Bool = false,
    loseFirstReply: Bool = false
  ) {
    guard canEditDemo, !checkingOwner,
      let (plan, started) = validatedReview(review: review, loss: loss, recovered: recovered)
    else { return }
    guard verifyOwner else {
      startSimulation(plan, started: started, loseFirstReply: loseFirstReply)
      return
    }
    ownerCheckTask = Task { [weak self, checkOwner] in
      guard !Task.isCancelled else { return }
      let result = await checkOwner(plan.apps.count)
      // A cancelled prompt can finish after a new review has started.
      guard !Task.isCancelled, let self else { return }
      self.ownerCheckTask = nil
      guard result == .verified else {
        let reason =
          switch result {
          case .cancelled: "was cancelled"
          case .denied: "failed"
          default: "is unavailable"
          }
        self.error = "Mac verification \(reason). No simulation started."
        self.cancelReview()
        return
      }
      guard
        let (current, start) = self.validatedReview(
          review: plan, loss: loss, recovered: recovered)
      else { return }
      self.startSimulation(current, started: start, loseFirstReply: loseFirstReply)
    }
  }

  private func startSimulation(
    _ review: DemoReview, started: ContinuousClock.Instant, loseFirstReply: Bool
  ) {
    let plan = review.apps
    journal.start(review, before: demoApps.count)
    running = true
    invalidateDrafts()
    stopRequested = false
    selected.removeAll()
    selectionStarted = nil
    completed = 0
    total = plan.count
    Task {
      var message = "Simulation verified"
      steps: for target in plan {
        guard !stopRequested else {
          message = "Simulation stopped"
          break
        }
        guard started.duration(to: now()) < Self.reviewLifetime else {
          message = "Simulation stopped: review expired"
          break
        }
        guard source == .demo,
          target.canSelect, demoApps.contains(target), apps == demoApps
        else {
          message = "Simulation stopped: inventory changed"
          break
        }
        if let issue = backupIssue(for: review.backup) {
          message = "Simulation stopped: \(issue)"
          break
        }
        do {
          try journal.recordIntent(for: target)
        } catch {
          message = "Simulation stopped: could not record the next step"
          break
        }
        inFlight = target.id
        let step = DemoStep(phoneID: review.phoneID, target: target, inventory: demoApps)
        let observed: DemoObservation
        do {
          observed = try await simulateStep(step)
          if loseFirstReply && completed == 0 {
            message = "Simulation stopped: reply lost"
            break
          }
        } catch {
          message = "Simulation interrupted: result unknown"
          break
        }
        let resolution: DemoStep.Resolution
        switch step.verify(observed) {
        case .success(let result): resolution = result
        case .failure(let failure):
          message = "Simulation stopped: \(failure.rawValue)"
          break steps
        }
        do {
          try journal.recordVerification(resolution)
        } catch {
          message = "Simulation stopped: could not record verification"
          break
        }
        guard case .removed(let verified) = resolution else {
          message = "Simulation stopped: request refused"
          break
        }
        demoApps = verified
        apps = verified
        completed += 1
      }
      inFlight = nil
      journal.finish(message)
      if needsDemoRecheck { setAgentEnabled(false) }
      running = false
      page = .history
    }
  }

  func stop() { stopRequested = true }

  func recheckDemo(receiptID: UUID) {
    guard source == .demo, !running, !busy, let receipt = journal.pendingRecheck,
      receipt.id == receiptID, let target = receipt.unverified
    else { return }
    let listing: DemoListing
    do {
      listing = try readDemo()
    } catch {
      self.error = "Couldn’t read the fictional phone. No request was retried."
      return
    }
    guard let result = listing.recheck(target, against: demoApps) else {
      error =
        "The demo phone or inventory didn’t match. Review stays paused. No request was retried."
      return
    }
    if result == .notListed { demoApps.removeAll { $0.id == target.id } }
    apps = demoApps
    lastScan = wallNow()
    error = nil
    journal.recordRecheck(result, for: receiptID)
  }

  // MARK: Agent

  var canUseAgent: Bool { canEditDemo || canEditUSBReview }

  // Only apps the owner could delete anyway.
  var agentCandidates: [PhoneApp] {
    source == .demo
      ? apps.filter(\.canSelect)
      : source == .usb ? apps.filter { DeletionRules.restriction(for: $0) == nil } : []
  }

  func setAgentEnabled(_ value: Bool) {
    agent?.stop()
    agent = nil
    agentEnabled = false
    agentRequest = nil
    allowedAgents.removeAll()
    deniedAgents.removeAll()
    invalidateDrafts()
    guard value, canUseAgent else { return }
    do {
      agent = try AgentBridge(model: self)
      agentEnabled = true
    } catch {
      self.error = "Agent Access couldn’t start. Close other copies of AppSnip and try again."
    }
  }

  enum AgentPermission { case allowed, denied, waiting }

  func agentPermission(for client: AgentBridge.Client) -> AgentPermission {
    if allowedAgents.contains(where: { $0.id == client.id }) { return .allowed }
    if deniedAgents.contains(client.id) { return .denied }
    if agentRequest == nil {
      agentRequest = client
      // The question may be behind the agent's window.
      NSApp?.requestUserAttention(.informationalRequest)
    }
    return .waiting
  }

  func answerAgent(_ client: AgentBridge.Client, allow: Bool) {
    guard agentEnabled, agentRequest == client else { return }
    agentRequest = nil
    if allow { allowedAgents.append(client) } else { deniedAgents.insert(client.id) }
  }

  func previewDraft() {
    if source == .demo { suggest(agentCandidates) }
  }

  // Shows a list to the owner. It never adds, approves or deletes anything itself.
  @discardableResult
  func suggest(_ items: [PhoneApp]) -> Bool {
    let candidates = agentCandidates
    guard canUseAgent, agentEnabled, selected.isEmpty, removalPlan == nil, !items.isEmpty,
      items.allSatisfy(candidates.contains)
    else { return false }
    startDraftWindow()
    draftIDs = Set(items.map(\.id))
    draftRevision = UUID()
    agentDraft = true
    page = source == .demo ? .suggestions : .apps
    return true
  }

  func reviewDraft() {
    guard source == .usb, agentDraft, canEditUSBReview else { return }
    storageReviewIDs.formUnion(agentCandidates.map(\.id).filter(draftIDs.contains))
    dismissDraft()
    page = .review
  }

  func dismissDraft() {
    agentDraft = false
    draftIDs.removeAll()
  }

  // A new request cannot extend the lifetime of previously issued references.
  func startDraftWindow() {
    expireDraftIfNeeded()
    guard draftDeadline == nil else { return }
    draftDeadline = now().advanced(by: Self.reviewLifetime)
    draftExpiry = Task { [weak self] in
      do { try await Task.sleep(for: Self.reviewLifetime) } catch { return }
      self?.expireDraftIfNeeded()
    }
  }

  func expireDraftIfNeeded() {
    if let draftDeadline, now() >= draftDeadline { invalidateDrafts() }
  }

  private func invalidateDrafts() {
    draftExpiry?.cancel()
    draftExpiry = nil
    draftDeadline = nil
    agent?.invalidateReferences()
    dismissDraft()
  }
}
