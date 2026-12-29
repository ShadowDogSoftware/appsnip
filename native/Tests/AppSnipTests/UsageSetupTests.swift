import Foundation
import SQLite3
import XCTest
import zlib

@testable import AppSnip

final class UsageSetupTests: XCTestCase {
  private let phone = PhoneHints(product: "iPhone99,1", build: "99A123", name: "Test phone")

  private final class MemoryStore: UsageConnectionStore {
    var values = [UsageConnection]()
    var value: UsageConnection? {
      get { values.first }
      set { values = newValue.map { [$0] } ?? [] }
    }
    var enabled: Bool { !values.isEmpty }
    var loads = 0
    var locked = false

    func load() throws -> [UsageConnection] {
      loads += 1
      guard !locked, values.isValid else { throw UsageIssue.savedConnection }
      return values
    }

    func save(_ connections: [UsageConnection]) throws {
      guard !locked else { throw UsageIssue.savedConnection }
      values = connections
    }
  }

  private struct Denied: UsageReading {
    func candidates(_ phone: PhoneHints, saved: UsageConnection?) throws -> [UsagePeer] {
      throw UsageIssue.permission(.sync)
    }
    func collect(_ phone: PhoneHints, peer: UsagePeer, ids: [String], saved: UsageConnection?)
      throws -> UsageResult
    {
      XCTFail("A blocked match must never read activity")
      throw UsageIssue.unsupported
    }
  }

  private func fakeUSB() throws -> Inventory {
    let json = """
      {"appCount":3,"unmatchedKeeps":0,"usbTag":"\(Data(repeating: 1, count: 32).base64EncodedString())","phone":{"product":"iPhone99,1","build":"99A123","name":"Test phone","osVersion":"27.3"},"apps":[
        {"bundleId":"example.a","applicationType":"User","keepById":true,"protected":true},
        {"bundleId":"example.b","applicationType":"User","keepById":true,"protected":true},
        {"bundleId":"example.other","applicationType":"System","keepById":true,"protected":true}
      ]}
      """
    return try InventoryReader.decode(Data(json.utf8))
  }

  @MainActor
  private func settle(_ model: AppModel) async throws {
    for _ in 0..<500 {
      if !model.busy && !model.reconnectingUsage && model.usageStep != .reading
        && model.usageStep != .checking
      {
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out waiting for usage setup")
  }

  @MainActor
  func testSkipAndDenialLeaveStorageAvailable() async throws {
    let scan = try fakeUSB()
    let model = AppModel(readUSB: { _ in scan }, reader: Denied())
    model.scanUSB()
    try await settle(model)
    XCTAssertEqual(model.deviceName, "Test phone")
    XCTAssertEqual(model.deviceDetail, "iPhone99,1 · iOS 27.3")
    XCTAssertNil(model.usageStep)
    model.startUsage()
    XCTAssertEqual(model.usageStep, .setup)
    model.cancelUsage()
    XCTAssertTrue(model.usageSkipped)
    model.startUsage()
    model.checkUsage()
    try await settle(model)
    XCTAssertEqual(model.usageStep, .issue(.permission(.sync)))
    model.confirmUsage()
    XCTAssertNil(model.activity)
    model.cancelUsage()
    XCTAssertEqual(model.page, .overview)
    XCTAssertEqual(model.apps.count, 2)
    XCTAssertTrue(model.apps.allSatisfy { $0.activeDays == nil && $0.isProtected })
  }

  private func fixture() throws -> URL {
    // Foundation can present /private/var as /var, a symlink rejected by O_NOFOLLOW_ANY.
    let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(path) }
    let root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    for folder in UsageFolder.allCases {
      try FileManager.default.createDirectory(
        at: folder.url(in: root), withIntermediateDirectories: true)
    }
    return root
  }

  private func database(_ url: URL, _ sql: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw UsageIssue.unsupported }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw UsageIssue.unsupported }
  }

  private func prepare(_ root: URL) throws {
    try database(
      UsageFolder.sync.url(in: root).appendingPathComponent("sync.db"),
      """
      CREATE TABLE DevicePeer(device_identifier,ids_device_identifier,me,name,model,platform);
      INSERT INTO DevicePeer VALUES('phone-1','link-1',0,'','99A123',2);
      """)
    try database(
      UsageFolder.models.url(in: root).appendingPathComponent("knowledgeC.db"),
      """
      CREATE TABLE ZSYNCPEER(ZRAPPORTID,ZMODEL);
      INSERT INTO ZSYNCPEER VALUES('link-1','iPhone99,1');
      """)
  }

  func testMetadataIncludesCommittedWALWithoutChangingFiles() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let sync = UsageFolder.sync.url(in: root).appendingPathComponent("sync.db")
    // Match macOS: another process owns the writable shared-memory mapping.
    // SQLite connections within one process can share a writer's mapping.
    let writer = Process()
    let input = Pipe()
    let output = Pipe()
    writer.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    writer.arguments = ["-noinit", "-batch", "-safe", "-bail", sync.path]
    writer.standardInput = input
    writer.standardOutput = output
    try writer.run()
    defer {
      try? input.fileHandleForWriting.close()
      writer.waitUntilExit()
    }
    try input.fileHandleForWriting.write(
      contentsOf: Data(
        "PRAGMA journal_mode=WAL; UPDATE DevicePeer SET name='Test phone'; SELECT changes();\n".utf8
      ))
    XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 6), Data("wal\n1\n".utf8))
    func snapshot() throws -> [Data] {
      try ["", "-wal", "-shm"].map { try Data(contentsOf: URL(fileURLWithPath: sync.path + $0)) }
    }
    let before = try snapshot()
    let peer = try XCTUnwrap(UsageReader(library: root).candidates(phone).first)
    XCTAssertEqual(peer.nameMatch, .matches)
    XCTAssertTrue(try snapshot() == before)
  }

  // Gives a device a folder with activity from the last hour.
  private func addActivity(_ root: URL, _ peer: String, synced: Date = Date()) throws {
    let folder = UsageFolder.activity.url(in: root).appendingPathComponent(peer)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("123")
    try segment().write(to: file)
    try FileManager.default.setAttributes([.modificationDate: synced], ofItemAtPath: file.path)
  }

  func testOnlyDevicesThatCouldBeThisPhoneAreOffered() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let service = UsageReader(library: root)
    let sync = UsageFolder.sync.url(in: root).appendingPathComponent("sync.db")
    let models = UsageFolder.models.url(in: root).appendingPathComponent("knowledgeC.db")
    let only = try service.candidates(phone)
    XCTAssertEqual(only.map(\.id), ["phone-1"])
    XCTAssertEqual(only[0].model, .matches)
    XCTAssertEqual(only[0].build, .matches)
    XCTAssertEqual(only[0].nameMatch, .unknown)
    // An iOS update or a rename may not have synced yet.
    let updated = PhoneHints(product: phone.product, build: "99B456", name: "New name")
    XCTAssertEqual(try service.candidates(updated).first?.build, .differs)
    let other = PhoneHints(product: "iPhone99,2", build: phone.build, name: phone.name)
    XCTAssertThrowsError(try service.candidates(other)) {
      XCTAssertEqual($0 as? UsageIssue, .mismatch)
    }

    // Another model, a device with no link or model, a twin and one with nothing synced.
    try database(
      sync,
      """
      INSERT INTO DevicePeer VALUES('tablet','link-t',0,'Tablet','99A123',2);
      INSERT INTO DevicePeer VALUES('old',NULL,0,'Old phone',NULL,2);
      INSERT INTO DevicePeer VALUES('older',NULL,0,NULL,NULL,2);
      INSERT INTO DevicePeer VALUES('twin','link-2',0,'Test phone','99A123',2);
      INSERT INTO DevicePeer VALUES('../bad','link-3',0,'Test phone','99A123',2);
      """)
    try database(
      models,
      "INSERT INTO ZSYNCPEER VALUES('link-t','iPad99,1'); INSERT INTO ZSYNCPEER VALUES('link-2','iPhone99,1');"
    )
    XCTAssertThrowsError(try service.candidates(phone)) {
      XCTAssertEqual($0 as? UsageIssue, .waiting)
    }
    try addActivity(root, "phone-1")
    try addActivity(root, "tablet")
    XCTAssertEqual(try service.candidates(phone).map(\.id), ["phone-1"])
    try addActivity(root, "old", synced: Date(timeIntervalSince1970: 1_700_000_000))
    try addActivity(root, "twin")
    let choices = try service.candidates(phone)
    XCTAssertEqual(choices.map(\.id), ["twin", "phone-1", "old"], "Best match first.")
    XCTAssertEqual(choices.last?.model, .unknown)
    XCTAssertEqual(choices.last?.lastSynced, Date(timeIntervalSince1970: 1_700_000_000))
    XCTAssertEqual(
      try service.collect(phone, peer: choices[1], ids: ["example.a"]).summary.observedApps, 1)

    try database(
      sync, "UPDATE DevicePeer SET device_identifier='gone' WHERE device_identifier='twin';")
    XCTAssertThrowsError(try service.collect(phone, peer: choices[0], ids: ["example.a"])) {
      XCTAssertEqual($0 as? UsageIssue, .mismatch)
    }
  }

  // From the real scanner and a pretend iPhone to usage shown next to each app.
  @MainActor
  func testChoosingAmongSeveralDevicesEndToEnd() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try database(
      UsageFolder.sync.url(in: root).appendingPathComponent("sync.db"),
      """
      CREATE TABLE DevicePeer(device_identifier,ids_device_identifier,me,name,model,platform);
      INSERT INTO DevicePeer VALUES('mine','link-1',0,'Test phone','26A1',2);
      INSERT INTO DevicePeer VALUES('drawer',NULL,0,'Old phone',NULL,2);
      """)
    try database(
      UsageFolder.models.url(in: root).appendingPathComponent("knowledgeC.db"),
      """
      CREATE TABLE ZSYNCPEER(ZRAPPORTID,ZMODEL);
      INSERT INTO ZSYNCPEER VALUES('link-1','iPhone17,1');
      """)
    try addActivity(root, "mine")
    try addActivity(root, "drawer", synced: Date(timeIntervalSince1970: 1_700_000_000))
    let device = try FakePhone([.init("A", "example.a"), .init("B", "example.b")])
    let helpers = device.helpers
    let store = MemoryStore()
    let model = AppModel(
      readUSB: { try USBReader.scan($0, helpers: helpers) }, reader: UsageReader(library: root),
      connectionStore: store)
    model.scanUSB()
    try await settle(model)
    model.startUsage()
    model.checkUsage()
    try await settle(model)
    guard case .choose(let peers) = model.usageStep else { return XCTFail("Expected a choice") }
    XCTAssertEqual(peers.map(\.id), ["mine", "drawer"])
    XCTAssertNil(model.activity, "Nothing is read before the owner chooses.")
    model.confirmUsage()
    XCTAssertNil(model.activity)
    model.chooseUsage(peers[0])
    XCTAssertEqual(model.usageStep, .confirm(peers[0]))
    model.confirmUsage(remember: true)
    try await settle(model)
    XCTAssertNil(model.usageStep)
    XCTAssertEqual(model.apps.first { $0.id == "example.a" }?.activeDays, 1)
    XCTAssertNil(model.apps.first { $0.id == "example.b" }?.activeDays)
    model.refresh()
    model.scanUSB()
    try await settle(model)
    XCTAssertNil(model.usageStep, "A remembered device isn’t asked about again.")
    XCTAssertEqual(model.apps.first { $0.id == "example.a" }?.activeDays, 1)
  }

  // Blocks a chosen number of checks, as macOS does when it wants a folder allowed again.
  private final class Blocked: UsageReading, @unchecked Sendable {
    let reader: UsageReader
    var remaining = 0
    init(_ reader: UsageReader) { self.reader = reader }

    func candidates(_ phone: PhoneHints, saved: UsageConnection?) throws -> [UsagePeer] {
      if remaining > 0 {
        remaining -= 1
        throw UsageIssue.permission(.sync)
      }
      return try reader.candidates(phone, saved: saved)
    }

    func collect(_ phone: PhoneHints, peer: UsagePeer, ids: [String], saved: UsageConnection?)
      throws -> UsageResult
    {
      try reader.collect(phone, peer: peer, ids: ids, saved: saved)
    }
  }

  @MainActor
  func testRemembersEveryPhoneAndNeverAsksTwice() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    // Two unnamed phones of the same model, so only the owner can tell them apart.
    try database(
      UsageFolder.sync.url(in: root).appendingPathComponent("sync.db"),
      """
      CREATE TABLE DevicePeer(device_identifier,ids_device_identifier,me,name,model,platform);
      INSERT INTO DevicePeer VALUES('first','link-1',0,NULL,'27D1',2);
      INSERT INTO DevicePeer VALUES('second','link-2',0,NULL,'27D1',2);
      """)
    try database(
      UsageFolder.models.url(in: root).appendingPathComponent("knowledgeC.db"),
      """
      CREATE TABLE ZSYNCPEER(ZRAPPORTID,ZMODEL);
      INSERT INTO ZSYNCPEER VALUES('link-1','iPhone17,1'); INSERT INTO ZSYNCPEER VALUES('link-2','iPhone17,1');
      """)
    try addActivity(root, "first")
    try addActivity(root, "second")
    let device = try FakePhone([.init("A", "example.a")])
    let helpers = device.helpers
    let store = MemoryStore()
    let reader = Blocked(UsageReader(library: root))
    func open() -> AppModel {
      AppModel(
        readUSB: { try USBReader.scan($0, helpers: helpers) }, reader: reader,
        connectionStore: store)
    }
    let udids = [FakePhone.udid, "00008140-FFFFFFFFFFFFFFFF"]

    var model = open()
    for (udid, choice) in zip(udids, ["first", "second"]) {
      device.udids = [udid]
      try device.update()
      if model.source == .usb {
        model.refresh()
        model.switchPhone()
      } else {
        model.scanUSB()
      }
      try await settle(model)
      XCTAssertFalse(model.rememberedPhone)
      XCTAssertNil(model.activity, "One phone’s activity never appears for another.")
      model.startUsage()
      model.checkUsage()
      try await settle(model)
      guard case .choose(let peers) = model.usageStep else { return XCTFail("Expected a choice") }
      model.chooseUsage(try XCTUnwrap(peers.first { $0.id == choice }))
      model.confirmUsage(remember: true)
      try await settle(model)
      XCTAssertNotNil(model.activity)
    }
    XCTAssertEqual(store.values.count, 2)

    // After a restart, both load by themselves, in any order.
    model = open()
    for udid in udids + udids.reversed() {
      device.udids = [udid]
      try device.update()
      if model.source == .usb {
        model.refresh()
        model.switchPhone()
      } else {
        model.scanUSB()
      }
      try await settle(model)
      XCTAssertNil(model.usageStep)
      XCTAssertNil(model.reconnectIssue)
      XCTAssertNotNil(model.activity)
    }

    // A folder prompt only asks about the folder. The saved choice is kept.
    reader.remaining = 2
    model.refresh()
    model.scanUSB()
    try await settle(model)
    XCTAssertEqual(model.reconnectIssue, .permission(.sync))
    model.startUsage()
    try await settle(model)
    XCTAssertEqual(model.usageStep, .issue(.permission(.sync)))
    model.checkUsage()
    try await settle(model)
    XCTAssertNil(model.usageStep, "No device picker or confirmation.")
    XCTAssertNotNil(model.activity)

    // The same goes for changing your mind after Not now.
    model.skipUsage()
    model.refresh()
    model.scanUSB()
    try await settle(model)
    XCTAssertNil(model.activity)
    model.startUsage()
    try await settle(model)
    XCTAssertNil(model.usageStep)
    XCTAssertNotNil(model.activity)

    // Forgetting one phone keeps the other.
    model.forgetUsage()
    XCTAssertEqual(store.values.count, 1)
    XCTAssertTrue(model.hasSavedUsage)
    XCTAssertFalse(model.rememberedPhone)
    XCTAssertNil(model.activity)
  }

  @MainActor
  func testSavedDeviceThatDisappearedLeadsBackToTheChoice() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    try addActivity(root, "phone-1")
    let store = MemoryStore()
    let scan = try fakeUSB()
    let model = AppModel(
      readUSB: { _ in scan }, reader: UsageReader(library: root), connectionStore: store)
    model.scanUSB()
    try await settle(model)
    model.startUsage()
    model.checkUsage()
    try await settle(model)
    model.confirmUsage(remember: true)
    try await settle(model)
    XCTAssertEqual(store.values.count, 1)
    try database(
      UsageFolder.sync.url(in: root).appendingPathComponent("sync.db"),
      "UPDATE DevicePeer SET device_identifier='phone-2';")
    model.refresh()
    model.scanUSB()
    try await settle(model)
    XCTAssertEqual(model.reconnectIssue, .mismatch)
    model.startUsage()
    try await settle(model)
    XCTAssertEqual(model.usageStep, .issue(.mismatch))
    model.checkUsage()
    try await settle(model)
    guard case .confirm(let peer) = model.usageStep else { return XCTFail("Expected a choice") }
    XCTAssertEqual(peer.id, "phone-2")
  }

  func testReadsTheSinglePhoneSavedByOlderVersions() throws {
    let old = UsageConnection(
      key: Data(repeating: 1, count: 32), tag: Data(repeating: 2, count: 32),
      peer: UsagePeer(id: "a", link: "b"))
    XCTAssertEqual(try LocalUsageConnectionStore.decode(JSONEncoder().encode(old)), [old])
    let other = UsageConnection(
      key: old.key, tag: Data(repeating: 3, count: 32), peer: UsagePeer(id: "c", link: ""))
    let both = [old].remembering(other)
    XCTAssertEqual(try LocalUsageConnectionStore.decode(JSONEncoder().encode(both)), both)
    XCTAssertEqual(both.remembering(old), [other, old])
    let newKey = UsageConnection(
      key: Data(repeating: 9, count: 32), tag: old.tag, peer: UsagePeer(id: "a", link: "b"))
    XCTAssertEqual(both.remembering(newKey), [newKey])
    XCTAssertThrowsError(try LocalUsageConnectionStore.decode(Data("[]".utf8)))
    XCTAssertThrowsError(try LocalUsageConnectionStore.decode(JSONEncoder().encode([old, newKey])))
  }

  // Uses the real Keychain with an item that exists only during this test.
  func testKeychainItemSurvivesSavingAndReading() throws {
    let item = LocalKeychainItem(service: "com.shadowdog.appsnip.test", account: UUID().uuidString)
    defer { try? item.delete() }
    XCTAssertThrowsError(try item.read())
    try item.save(Data("one".utf8))
    XCTAssertEqual(try item.read(), Data("one".utf8))
    try item.save(Data("two".utf8))
    XCTAssertEqual(try item.read(), Data("two".utf8))
    try item.delete()
    XCTAssertThrowsError(try item.read())
  }

  func testUnnamedDevicesShowTheModelAndTheLikelyMatch() {
    let mine = UsagePeer(id: "a", link: "a", model: .matches, build: .matches)
    let other = UsagePeer(id: "b", link: "")
    XCTAssertEqual(mine.title(model: "iPhone 16 Pro"), "iPhone 16 Pro")
    XCTAssertEqual(other.title(model: "iPhone 16 Pro"), "Unknown device")
    XCTAssertEqual(UsagePeer.likely([mine, other]), mine)
    let twin = UsagePeer(id: "c", link: "c", name: "Twin", model: .matches, build: .matches)
    XCTAssertEqual(twin.title(model: "iPhone 16 Pro"), "Twin")
    XCTAssertNil(UsagePeer.likely([mine, twin]), "Two equal matches mean AppSnip can’t tell.")
    XCTAssertNil(UsagePeer.likely([other]))
  }

  func testUnreadableModelListStillOffersDevices() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    try FileManager.default.removeItem(
      at: UsageFolder.models.url(in: root).appendingPathComponent("knowledgeC.db"))
    XCTAssertEqual(try UsageReader(library: root).candidates(phone).first?.model, .unknown)
  }

  func testOneDamagedFileDoesNotHideTheRest() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let service = UsageReader(library: root)
    let peer = try service.candidates(phone)[0]
    try addActivity(root, "phone-1")
    let folder = UsageFolder.activity.url(in: root).appendingPathComponent("phone-1")
    try Data(repeating: 7, count: 64).write(to: folder.appendingPathComponent("124"))
    let result = try service.collect(phone, peer: peer, ids: ["example.a"])
    XCTAssertEqual(result.summary.observedApps, 1)
    XCTAssertEqual(result.summary.skippedRecords, 1)
    try FileManager.default.removeItem(at: folder.appendingPathComponent("123"))
    XCTAssertThrowsError(try service.collect(phone, peer: peer, ids: ["example.a"])) {
      XCTAssertEqual($0 as? UsageIssue, .unsupported)
    }
  }

  func testEveryProblemHasItsOwnCode() {
    let issues: [UsageIssue] = [
      .savedConnection, .permission(.sync), .missingActivityFolder, .unavailable, .waiting,
      .ambiguous, .mismatch, .changing, .unsupported, .noMatches,
    ]
    XCTAssertEqual(Set(issues.map(\.code)).count, issues.count)
    XCTAssertTrue(issues.allSatisfy { $0.message.hasSuffix("(ST-\($0.code))") })
  }

  func testMissingActivityDirectoryIsNotAPermissionRequest() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let service = UsageReader(library: root)
    let peer = try service.candidates(phone)[0]
    let folder = UsageFolder.activity.url(in: root)
    XCTAssertThrowsError(try service.collect(phone, peer: peer, ids: ["example.a"])) {
      XCTAssertEqual($0 as? UsageIssue, .waiting)
    }

    try FileManager.default.removeItem(at: folder)
    XCTAssertThrowsError(try service.collect(phone, peer: peer, ids: ["example.a"])) {
      XCTAssertEqual($0 as? UsageIssue, .missingActivityFolder)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
  }

  func testRememberedPeerStillRejectsAliasCollisionsAndConflictingHints() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let service = UsageReader(library: root)
    let peer = try service.candidates(phone)[0]
    let saved = UsageConnection(
      key: Data(repeating: 1, count: 32),
      tag: Data(repeating: 2, count: 32), peer: peer)
    let sync = UsageFolder.sync.url(in: root).appendingPathComponent("sync.db")
    for (id, link) in [("PHONE-1", "link-2"), ("phone-2", "LINK-1")] {
      try database(sync, "INSERT INTO DevicePeer VALUES('\(id)','\(link)',0,'','99A123',2);")
      XCTAssertThrowsError(try service.candidates(phone, saved: saved)) {
        XCTAssertEqual($0 as? UsageIssue, .ambiguous)
      }
      try database(sync, "DELETE FROM DevicePeer WHERE device_identifier='\(id)';")
    }
    // The owner confirmed this device, so an iOS update that hasn't synced doesn't matter.
    try database(sync, "UPDATE DevicePeer SET model='99B456';")
    XCTAssertEqual(try service.candidates(phone, saved: saved).map(\.id), ["phone-1"])
    try database(sync, "UPDATE DevicePeer SET model='99A123', ids_device_identifier='link-2';")
    XCTAssertThrowsError(try service.candidates(phone, saved: saved)) {
      XCTAssertEqual($0 as? UsageIssue, .mismatch)
    }
  }

  private func segment() -> Data {
    var result = Data("SEGB".utf8)
    func append<T: FixedWidthInteger>(_ value: T) {
      var raw = value.littleEndian
      withUnsafeBytes(of: &raw) { result.append(contentsOf: $0) }
    }
    append(UInt32(1))
    result.append(Data(repeating: 0, count: 24))
    let eventTime = (Date().timeIntervalSinceReferenceDate - 3600).bitPattern
    var record: [UInt8] = [24, 1, 33]
    record += withUnsafeBytes(of: eventTime.littleEndian) { Array($0) }
    record += [50, 9] + Array("example.a".utf8)
    append(UInt32(crc32(0, record, UInt32(record.count))))
    append(UInt32(0))
    result.append(contentsOf: record)
    append(UInt32(result.count - 32))
    append(UInt32(1))
    append(eventTime)
    return result
  }

  @MainActor
  func testRememberedUsageRequiresSamePhoneAndPeerAndCanBeForgotten() async throws {
    let store = MemoryStore()
    let scan = try fakeUSB()
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let service = UsageReader(library: root)
    let dir = UsageFolder.activity.url(in: root).appendingPathComponent("phone-1")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    try segment().write(to: dir.appendingPathComponent("123"))
    let first = AppModel(readUSB: { _ in scan }, reader: service, connectionStore: store)
    first.scanUSB()
    try await settle(first)
    XCTAssertNil(first.activity)
    first.startUsage()
    first.checkUsage()
    try await settle(first)
    XCTAssertNil(store.value)
    first.confirmUsage(remember: true)
    try await settle(first)
    let saved = try XCTUnwrap(store.value)
    XCTAssertTrue(first.rememberedPhone)
    XCTAssertEqual(first.activity?.observedApps, 1)
    first.disconnect()
    XCTAssertNil(first.activity)
    XCTAssertTrue(first.hasSavedUsage)
    let sync = UsageFolder.sync.url(in: root).appendingPathComponent("sync.db")
    let models = UsageFolder.models.url(in: root).appendingPathComponent("knowledgeC.db")
    try database(sync, "INSERT INTO DevicePeer VALUES('other','other-link',0,'','99A123',2);")
    try database(models, "INSERT INTO ZSYNCPEER VALUES('other-link','iPhone99,1');")
    try addActivity(root, "other")
    XCTAssertEqual(try service.candidates(phone).count, 2)
    let same = AppModel(
      readUSB: { request in
        guard request.dropFirst().prefix(32) == saved.key else { throw ScanError.phoneMismatch }
        return scan
      }, reader: service, connectionStore: store)
    XCTAssertEqual(store.loads, 0, "Launching does not access Keychain or Screen Time.")
    same.scanUSB()
    try await settle(same)
    XCTAssertNil(same.usageStep)
    XCTAssertNil(same.reconnectIssue)
    XCTAssertEqual(same.activity?.observedApps, 1)
    try database(models, "DELETE FROM ZSYNCPEER WHERE ZRAPPORTID='other-link';")
    same.refresh()
    same.scanUSB()
    try await settle(same)
    XCTAssertEqual(same.apps.first?.activeDays, 1)
    XCTAssertNil(same.usageStep)
    same.disconnect()

    let different = AppModel(
      readUSB: { _ in
        var other = scan
        other.usbTag = Data(repeating: 2, count: 32)
        return other
      }, reader: Denied(), connectionStore: store)
    different.scanUSB()
    try await settle(different)
    XCTAssertFalse(different.rememberedPhone)
    XCTAssertNil(different.reconnectIssue)
    XCTAssertNil(different.activity)
    different.disconnect()

    try database(models, "INSERT INTO ZSYNCPEER VALUES('other-link','iPhone99,1');")
    try database(
      sync, "UPDATE DevicePeer SET device_identifier='phone-2' WHERE device_identifier='phone-1';")
    same.scanUSB()
    try await settle(same)
    XCTAssertEqual(same.reconnectIssue, .mismatch)
    XCTAssertNil(same.usageStep)
    XCTAssertNil(same.activity)
    XCTAssertTrue(same.apps.allSatisfy { $0.activeDays == nil && $0.isProtected })
    same.forgetUsage()
    XCTAssertNil(store.value)
    same.disconnect()
    try database(
      sync, "UPDATE DevicePeer SET device_identifier='phone-1' WHERE device_identifier='phone-2';")
    first.scanUSB()
    try await settle(first)
    XCTAssertNil(first.activity)
    XCTAssertNil(first.reconnectIssue)
  }

  @MainActor
  func testKeychainSaveFailureKeepsCurrentInsightsWithoutEnablingReconnect() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let dir = UsageFolder.activity.url(in: root).appendingPathComponent("phone-1")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    try segment().write(to: dir.appendingPathComponent("123"))
    let scan = try fakeUSB()
    let store = MemoryStore()
    store.locked = true
    let model = AppModel(
      readUSB: { _ in scan }, reader: UsageReader(library: root), connectionStore: store)
    model.scanUSB()
    try await settle(model)
    model.startUsage()
    model.checkUsage()
    try await settle(model)
    model.confirmUsage(remember: true)
    try await settle(model)
    XCTAssertEqual(model.activity?.observedApps, 1)
    XCTAssertNotNil(model.error)
    XCTAssertFalse(model.hasSavedUsage || model.rememberedPhone || store.enabled)
    model.disconnect()
    model.scanUSB()
    try await settle(model)
    XCTAssertNil(model.activity)
    XCTAssertNil(model.usageStep)
    XCTAssertEqual(store.loads, 0)
    XCTAssertEqual(model.apps.count, 2)
  }

  @MainActor
  func testForgettingUsageDoesNotForgetAlwaysKeep() async throws {
    let scan = try storageReviewFixture()
    let store = MemoryStore()
    let keeps = TestKeepStore()
    store.value = UsageConnection(
      key: Data(repeating: 11, count: 32), tag: try XCTUnwrap(scan.usbTag),
      peer: UsagePeer(id: "sample", link: "sample-link", model: .matches))
    let model = AppModel(
      readUSB: { _ in scan }, reader: Denied(), connectionStore: store, keepStore: keeps)
    model.scanUSB()
    try await settle(model)
    XCTAssertEqual(model.reconnectIssue, .permission(.sync))
    model.setKeep(.always, for: try XCTUnwrap(model.apps.first))
    model.forgetUsage()
    XCTAssertNil(store.value)
    XCTAssertTrue(try XCTUnwrap(model.apps.first).alwaysKept)
    model.disconnect()
    model.scanUSB()
    try await settle(model)
    XCTAssertNil(model.reconnectIssue)
    XCTAssertTrue(try XCTUnwrap(model.apps.first).alwaysKept)
    XCTAssertFalse(model.hasSavedUsage)
    XCTAssertEqual(store.loads, 1)
  }

  @MainActor
  func testUnavailableSavedConnectionLeavesStorageAndDoesNotPrompt() async throws {
    let scan = try fakeUSB()
    let store = MemoryStore()
    let peer = UsagePeer(id: "sample", link: "sample-link", model: .matches)
    store.value = UsageConnection(
      key: Data(repeating: 5, count: 32), tag: try XCTUnwrap(scan.usbTag), peer: peer)
    store.locked = true
    let model = AppModel(readUSB: { _ in scan }, reader: Denied(), connectionStore: store)
    model.scanUSB()
    try await settle(model)
    XCTAssertEqual(model.reconnectIssue, .savedConnection)
    XCTAssertEqual(model.apps.count, 2)
    XCTAssertNil(model.usageStep)
    XCTAssertNil(model.activity)
    model.disconnect()
    store.locked = false
    model.scanUSB()
    try await settle(model)
    XCTAssertEqual(model.reconnectIssue, .permission(.sync))
    XCTAssertNil(model.usageStep)
    XCTAssertNil(model.activity)
    model.clearUsage()
    XCTAssertNil(store.value)
    XCTAssertFalse(model.hasSavedUsage)
  }

  @MainActor
  func testGuidedUSBToUsageWithoutFilesFromUser() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try prepare(root)
    let scan = try fakeUSB()
    let service = UsageReader(library: root)
    let store = MemoryStore()
    let model = AppModel(readUSB: { _ in scan }, reader: service, connectionStore: store)
    model.scanUSB()
    try await settle(model)
    model.toggleStorageReview(try XCTUnwrap(model.apps.first))
    model.startUsage()
    model.checkUsage()
    try await settle(model)
    // No activity directory exists for this peer until after the consent screen.
    guard case .confirm = model.usageStep else { return XCTFail("Expected phone confirmation") }
    XCTAssertNil(model.activity)
    let dir = UsageFolder.activity.url(in: root).appendingPathComponent("phone-1")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    try segment().write(to: dir.appendingPathComponent("123"))
    model.confirmUsage()
    try await settle(model)
    XCTAssertNil(store.value)
    XCTAssertNil(model.usageStep)
    XCTAssertEqual(model.activity?.observedApps, 1)
    XCTAssertEqual(model.storageReviewApps.first?.activeDays, 1)
    XCTAssertFalse(
      DeletionRules.warnings(for: try XCTUnwrap(model.storageReviewApps.first)).isEmpty)
    XCTAssertFalse(model.canReview)
    XCTAssertEqual(model.apps.first?.activeDays, 1)
    XCTAssertNil(model.apps.last?.activeDays)
    XCTAssertTrue(model.apps.allSatisfy { $0.isProtected && !$0.canSelect })
    XCTAssertEqual(model.systemItems.count, 1)
    model.clearUsage()
    XCTAssertNil(model.activity)
    XCTAssertEqual(model.storageReviewApps.map(\.id), ["example.a"])
    XCTAssertNil(model.storageReviewApps.first?.activeDays)
    XCTAssertTrue(model.apps.allSatisfy { $0.activeDays == nil })
    model.startUsage()
    model.checkUsage()
    model.disconnect()
    try await settle(model)
    XCTAssertNil(model.usageStep)
    XCTAssertTrue(model.apps.isEmpty)
  }
}
