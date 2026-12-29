import AppKit
import SwiftUI
import XCTest

@testable import AppSnip

final class RenderingTests: XCTestCase {
  private struct MockUsage: UsageReading {
    var peers = [
      UsagePeer(
        id: "sample", link: "sample-link", name: "Test phone", model: .matches, build: .matches)
    ]
    func candidates(_ phone: PhoneHints, saved: UsageConnection?) throws -> [UsagePeer] { peers }

    func collect(_ phone: PhoneHints, peer: UsagePeer, ids: [String], saved: UsageConnection?)
      throws -> UsageResult
    {
      throw UsageIssue.permission(.activity)
    }
  }

  @MainActor
  func testEscapeCancelsUsageSetupWithoutDiscardingStorage() async throws {
    _ = NSApplication.shared
    let model = AppModel(readUSB: { _ in try storageReviewFixture() }, reader: MockUsage())
    model.scanUSB()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    let inventory = model.apps
    XCTAssertFalse(inventory.isEmpty)
    model.startUsage()
    XCTAssertEqual(model.usageStep, .setup)
    try await pressEscape(in: UsageSetupView(model: model), size: NSSize(width: 530, height: 520))
    XCTAssertNil(model.usageStep)
    XCTAssertTrue(model.usageSkipped)
    XCTAssertEqual(model.apps, inventory)
    XCTAssertNil(model.activity)
  }

  @MainActor
  func testEscapeFromReviewDiscardsSelectionWithoutDispatch() async throws {
    _ = NSApplication.shared
    let model = AppModel()
    model.loadDemo()
    model.toggle(try XCTUnwrap(model.apps.first(where: \.canSelect)))
    model.page = .review
    XCTAssertTrue(model.canReview)
    try await pressEscape(in: ReviewView(model: model), size: NSSize(width: 690, height: 600))
    XCTAssertEqual(model.page, .suggestions)
    XCTAssertTrue(model.selected.isEmpty && model.receipts.isEmpty)
    XCTAssertFalse(model.running)
  }

  @MainActor
  func testFinalConfirmationEscapeNeverInitiatesOwnerCheck() async throws {
    _ = NSApplication.shared
    let model = AppModel(checkOwner: { _ in
      XCTFail("Opening the confirmation must not prompt")
      return .denied
    })
    model.loadDemo()
    model.apps.filter(\.canSelect).forEach(model.toggle)
    let review = try XCTUnwrap(model.demoReview)
    var cancelled = false
    let sheet = DemoConfirmation(
      model: model, plan: review, ready: true,
      confirm: { _, _ in XCTFail("Escape must not confirm") },
      cancel: { cancelled = true })
    let size = NSSize(width: 620, height: 530)
    let preview = sheet.background(Color(nsColor: .windowBackgroundColor))
    try await render(preview, size: size, name: "owner-confirmation")
    try await render(preview, size: size, name: "owner-confirmation-dark", appearance: .darkAqua)
    try await pressEscape(in: sheet, size: size)
    XCTAssertTrue(cancelled)
    XCTAssertEqual(model.demoReview, review)
    XCTAssertFalse(model.running || model.checkingOwner)
  }

  @MainActor
  private func pressEscape(in view: some View, size: NSSize) async throws {
    let host = NSHostingView(rootView: view)
    let bounds = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView = host
    host.frame = bounds
    try await Task.sleep(for: .milliseconds(50))
    host.layoutSubtreeIfNeeded()
    let escape = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
    XCTAssertTrue(window.performKeyEquivalent(with: escape))
  }

  @MainActor
  func testUsageTextWrapsInNarrowCardsAndSetupFitsSmallWindow() async throws {
    _ = NSApplication.shared
    let model = AppModel(
      readUSB: { _ in
        try InventoryReader.decode(
          Data(
            """
            {"appCount":1,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 1, count: 32).base64EncodedString())","phone":{"product":"iPhone17,1","build":"99A123","osVersion":"27.3","name":"Test phone"},"apps":[
              {"bundleId":"example.test","applicationType":"User","protected":true,"keepById":true}
            ]}
            """.utf8))
      }, reader: MockUsage())
    model.scanUSB()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(model.source, .usb)
    XCTAssertEqual(model.deviceDetail, "iPhone 16 Pro · iOS 27.3")
    let narrow = NSHostingView(rootView: UsageActions(model: model).frame(width: 210).lineLimit(1))
    let wide = NSHostingView(rootView: UsageActions(model: model).frame(width: 580).lineLimit(1))
    XCTAssertGreaterThan(narrow.fittingSize.height, wide.fittingSize.height)
    model.page = .privacy
    try await render(
      RootView(model: model), size: NSSize(width: 910, height: 600), name: "usage-privacy")
    let choice = AppModel(
      readUSB: { _ in try storageReviewFixture() },
      reader: MockUsage(peers: [
        UsagePeer(
          id: "a", link: "a", name: "My iPhone", model: .matches, nameMatch: .matches,
          build: .differs, lastSynced: Date(timeIntervalSince1970: 1_798_500_000)),
        UsagePeer(
          id: "b", link: "", name: nil, lastSynced: Date(timeIntervalSince1970: 1_760_000_000)),
      ]))
    choice.scanUSB()
    for _ in 0..<100 where choice.busy { try await Task.sleep(for: .milliseconds(10)) }
    choice.startUsage()
    choice.checkUsage()
    for _ in 0..<100 where choice.usageStep == .checking {
      try await Task.sleep(for: .milliseconds(10))
    }
    guard case .choose = choice.usageStep else { return XCTFail("Expected a choice") }
    try await render(
      UsageSetupView(model: choice).background(Color(nsColor: .windowBackgroundColor)),
      size: NSSize(width: 530, height: 520), name: "usage-choose")
    model.startUsage()
    for name in ["usage-setup", "usage-match", "usage-permission"] {
      if name == "usage-match" { model.checkUsage() }
      if name == "usage-permission" { model.confirmUsage() }
      for _ in 0..<100 where model.usageStep == .checking || model.usageStep == .reading {
        try await Task.sleep(for: .milliseconds(10))
      }
      try await render(
        UsageSetupView(model: model).background(Color(nsColor: .windowBackgroundColor)),
        size: NSSize(width: 530, height: 520), name: name)
    }
    XCTAssertEqual(model.usageStep, .issue(.permission(.activity)))
  }

  @MainActor
  func testRefreshSummaryAndChangesFitSmallWindow() async throws {
    _ = NSApplication.shared
    let model = AppModel(readUSB: { request in
      let fresh = request.count == 65
      let json = """
        {"appCount":2,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 1, count: 32).base64EncodedString())","apps":[
          {"bundleId":"example.puzzle","name":"Pocket Puzzle","version":"1","build":"\(fresh ? 1 : 2)","applicationType":"User","keepById":true,"protected":true},
          {"bundleId":"example.\(fresh ? "old" : "new")","name":"\(fresh ? "Old Trails" : "New Trails")","applicationType":"User","keepById":true,"protected":true}
        ]}
        """
      return try InventoryReader.decode(Data(json.utf8))
    })
    for pass in 0..<2 {
      if pass == 1 { model.refresh() }
      model.scanUSB()
      for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    }
    let changes = try XCTUnwrap(model.changes)
    try await render(RootView(model: model), size: NSSize(width: 910, height: 600), name: "refresh")
    try await render(
      ScanChangesView(changes: changes).background(Color(nsColor: .windowBackgroundColor)),
      size: NSSize(width: 560, height: 485), name: "changes")
  }

  @MainActor
  func testAccessWarningInUSBDetailsAndReview() async throws {
    _ = NSApplication.shared
    let model = AppModel(readUSB: { _ in
      let json = """
        {"appCount":1,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 3, count: 32).base64EncodedString())","apps":[
          {"bundleId":"example.mail.vpn","name":"Sample VPN","version":"2.1","build":"22","applicationType":"User","keepById":true,"protected":true,"reason":"VPN keyword","unverifiedStorage":{"staticDiskUsage":220000000,"dynamicDiskUsage":27000000}}
        ]}
        """
      return try InventoryReader.decode(Data(json.utf8))
    })
    model.scanUSB()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(model.firstSuggestion, .checkAccess)
    let app = try XCTUnwrap(model.apps.first)
    try await render(
      AppDetails(model: model, app: app).background(Color(nsColor: .windowBackgroundColor)),
      size: NSSize(width: 530, height: 555), name: "access-warning")
    model.toggleStorageReview(app)
    XCTAssertEqual(model.storageReviewApps, [app])
    XCTAssertFalse(model.canReview)
    model.page = .review
    try await render(
      RootView(model: model), size: NSSize(width: 910, height: 600), name: "access-review")
    model.setKeep(.connection, for: app)
    XCTAssertTrue(model.storageReviewIDs.isEmpty)
    XCTAssertEqual(model.apps.first?.decision, .protected)
  }

  @MainActor
  func testReviewedPhoneComparisonFitsSmallWindow() async throws {
    _ = NSApplication.shared
    let model = AppModel(readUSB: { try reviewedPhoneFixture($0) })
    model.scanUSB()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    model.apps.prefix(3).forEach(model.toggleStorageReview)
    model.page = .review
    model.refresh()
    model.scanUSB()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(model.changes?.reviewed.count, 3)
    try await render(
      RootView(model: model), size: NSSize(width: 910, height: 600), name: "reviewed-phone",
      appearance: .darkAqua)
  }

  @MainActor
  func testReadOnlyReviewFitsSmallWindow() async throws {
    _ = NSApplication.shared
    let model = AppModel(readUSB: { _ in try storageReviewFixture() }, keepStore: TestKeepStore())
    model.scanUSB()
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(model.source, .usb)
    model.apps.forEach(model.toggleStorageReview)
    XCTAssertEqual(model.storageReviewApps.count, 3)
    model.page = .apps
    try await render(
      InventoryView(
        model: model, filters: .constant(AppFilters(policy: .deletable)),
        group: .constant(.unknown), detail: .constant(nil)
      ).background(Color(nsColor: .windowBackgroundColor)),
      size: NSSize(width: 660, height: 600), name: "deletable-filter")
    for page in [Page.apps, .review] {
      model.page = page
      try await render(
        RootView(model: model), size: NSSize(width: 910, height: 600), name: "usb-\(page.rawValue)")
    }
    try await render(
      AppDetails(model: model, app: XCTUnwrap(model.apps.first))
        .background(Color(nsColor: .windowBackgroundColor)),
      size: NSSize(width: 530, height: 555), name: "usb-detail")
    model.setKeep(.always, for: try XCTUnwrap(model.apps.first))
    let saved = try XCTUnwrap(model.apps.first(where: \.alwaysKept))
    try await render(
      AppDetails(model: model, app: saved).background(Color(nsColor: .windowBackgroundColor)),
      size: NSSize(width: 530, height: 555), name: "saved-keep")
  }

  @MainActor
  func testLostReplyHistoryBeforeAndAfterReadOnlyCheck() async throws {
    _ = NSApplication.shared
    let model = AppModel()
    model.loadDemo()
    model.apps.filter(\.canSelect).prefix(2).forEach(model.toggle)
    model.simulateRemoval(
      review: model.demoReview, loss: true, recovered: model.selected, loseFirstReply: true)
    for _ in 0..<300 where model.running { try await Task.sleep(for: .milliseconds(10)) }
    let receipt = try XCTUnwrap(model.journal.pendingRecheck)
    let size = NSSize(width: 910, height: 600)
    try await render(RootView(model: model), size: size, name: "lost-reply")
    model.recheckDemo(receiptID: receipt.id)
    XCTAssertEqual(model.receipts.first?.recheck, .notListed)
    try await render(
      RootView(model: model), size: size, name: "rechecked-reply", appearance: .darkAqua)
  }

  @MainActor
  func testHistoryShowsRefusedAndSkippedAppsSeparately() async throws {
    _ = NSApplication.shared
    let model = AppModel(simulateStep: { step in
      let refused = step.inventory.count < Demo.inventory.apps.count
      return DemoObservation(
        stepID: step.id, phoneID: step.phoneID, reply: refused ? .refused : .completed,
        complete: true,
        apps: refused ? step.inventory : step.inventory.filter { $0.id != step.target.id })
    })
    model.loadDemo()
    let targets = Array(model.apps.filter(\.canSelect).prefix(3))
    targets.forEach(model.toggle)
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    for _ in 0..<100 where model.running { try await Task.sleep(for: .milliseconds(10)) }
    let receipt = try XCTUnwrap(model.receipts.first)
    XCTAssertEqual(receipt.removed, [targets[0]])
    XCTAssertEqual(receipt.refused, targets[1])
    XCTAssertEqual(receipt.skipped, [targets[2]])
    try await render(
      RootView(model: model), size: NSSize(width: 910, height: 600), name: "refused-history",
      appearance: .darkAqua)
  }

  @MainActor
  func testNativeViewsLayOutUsingOnlyDemoData() async throws {
    _ = NSApplication.shared
    let model = AppModel()
    let pages: [Page] = [
      .connect, .overview, .suggestions, .apps, .protected, .review, .privacy, .agents,
    ]
    for page in pages {
      if page == .overview { model.loadDemo() }
      if page == .review { model.apps.filter(\.canSelect).prefix(2).forEach(model.toggle) }
      model.page = page
      try await render(
        RootView(model: model), size: NSSize(width: 1160, height: 780), name: page.rawValue)
    }
    model.page = .review
    model.toggle(
      try XCTUnwrap(
        model.apps.first { $0.demoEligibility?.recovery == .redownloadable && $0.canSelect }))
    try await render(
      RootView(model: model), size: NSSize(width: 910, height: 600), name: "review-small-dark",
      appearance: .darkAqua)
  }

  @MainActor
  private func render(
    _ view: some View, size: NSSize, name: String, appearance: NSAppearance.Name = .aqua
  ) async throws {
    try await renderView(view, size: size, name: name, appearance: appearance)
  }
}

@MainActor
func renderView(
  _ view: some View, size: NSSize, name: String, appearance: NSAppearance.Name = .aqua
) async throws {
  let host = NSHostingView(rootView: view)
  let bounds = NSRect(origin: .zero, size: size)
  let window = NSWindow(
    contentRect: bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  defer { window.close() }
  window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
  window.contentView = host
  host.frame = bounds
  try await Task.sleep(for: .milliseconds(50))
  host.layoutSubtreeIfNeeded()
  XCTAssertLessThanOrEqual(host.fittingSize.width, bounds.width, name)
  XCTAssertLessThanOrEqual(host.fittingSize.height, bounds.height, name)
  if let directory = ProcessInfo.processInfo.environment["APPSNIP_RENDER_DEMO"] {
    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    let output = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(
      "\(name).png")
    try png.write(to: output, options: .withoutOverwriting)
  }
}
