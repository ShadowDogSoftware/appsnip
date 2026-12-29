import Foundation
import XCTest

@testable import AppSnip

// Runs examples/fake-phone.rs and helpers built to talk only to it. See scripts/check.sh.
final class FakePhone: @unchecked Sendable {
  struct App {
    var id: String
    var name: String?
    var kind = "User"
    var version: String? = "1.0"
    var build: String? = "1"
    var appBytes: Int? = 100_000_000
    var dataBytes: Int? = 5_000_000
    var appClip = false

    init(
      _ name: String?, _ id: String? = nil, kind: String = "User", appBytes: Int? = 100_000_000,
      dataBytes: Int? = 5_000_000, appClip: Bool = false
    ) {
      self.name = name
      self.id =
        id ?? "example." + (name ?? "").lowercased().replacingOccurrences(of: " ", with: "-")
      self.kind = kind
      self.appBytes = appBytes
      self.dataBytes = dataBytes
      self.appClip = appClip
    }

    var json: [String: Any] {
      var json: [String: Any] = ["id": id, "kind": kind, "appClip": appClip]
      json["name"] = name
      json["version"] = version
      json["build"] = build
      json["appBytes"] = appBytes
      json["dataBytes"] = dataBytes
      return json
    }
  }

  static let udid = "00008140-000A1B2C3D4E5F60"
  // Folder of wrappers named like the app's own helpers.
  let helpers: URL
  private let folder: URL
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()

  var apps: [App]
  var udids = [FakePhone.udid]
  var locked = false
  var trusted = true
  var page = 4
  var truncate: Int?
  var available = 5_000_000_000
  // By app ID: refuse, ignore, hang-up, unplug, update-another or wait.
  var deletions = [String: String]()

  init(_ apps: [App]) throws {
    self.apps = apps
    let build = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("target/fake-phone/debug")
    // Socket paths have a short limit, so this can't use the long temporary folder.
    folder = URL(fileURLWithPath: "/tmp/appsnip-\(UUID().uuidString.prefix(8))")
    helpers = folder.appendingPathComponent("helpers")
    let files = FileManager.default
    try files.createDirectory(at: helpers, withIntermediateDirectories: true)
    let socket = folder.appendingPathComponent("usb").path
    for (name, binary) in [("AppSnipUSB", "appsnip-usb"), ("AppSnipRemove", "appsnip-remove")] {
      let program = build.appendingPathComponent(binary)
      // A normal helper would look for a real iPhone. Never run one from a test.
      guard let code = try? Data(contentsOf: program, options: .alwaysMapped),
        code.range(of: Data("APPSNIP_FAKE_PHONE".utf8)) != nil
      else {
        XCTFail("Run ./scripts/check.sh to build the test helpers.")
        throw CocoaError(.fileNoSuchFile)
      }
      let wrapper = helpers.appendingPathComponent(name)
      try Data("#!/bin/sh\nAPPSNIP_FAKE_PHONE='\(socket)' exec '\(program.path)' \"$@\"\n".utf8)
        .write(to: wrapper)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    }
    let certificate = folder.appendingPathComponent("certificate.pem").path
    let key = folder.appendingPathComponent("key.pem").path
    // Without this, macOS's openssl makes a certificate too old for a modern connection.
    let config = folder.appendingPathComponent("openssl.cnf")
    try Data(
      "[req]\ndistinguished_name=n\nx509_extensions=e\n[n]\n[e]\nbasicConstraints=CA:TRUE\n".utf8
    ).write(to: config)
    let openssl = Process()
    openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    openssl.arguments =
      [
        "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=Fake phone",
        "-config", config.path,
        "-keyout", key, "-out", certificate,
      ]
    openssl.standardError = FileHandle.nullDevice
    try openssl.run()
    openssl.waitUntilExit()
    process.executableURL = build.appendingPathComponent("examples/fake-phone")
    process.arguments = [socket, certificate, key]
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    _ = try read()
    try update()
  }

  deinit {
    process.terminate()
    try? FileManager.default.removeItem(at: folder)
  }

  private func read() throws -> [String: Any] {
    var line = Data()
    while line.last != 10 {
      let bytes = output.fileHandleForReading.availableData
      if bytes.isEmpty { throw CocoaError(.fileReadUnknown) }
      line += bytes
    }
    return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
  }

  @discardableResult
  private func send(_ command: [String: Any]) throws -> [String: Any] {
    try input.fileHandleForWriting.write(
      contentsOf: JSONSerialization.data(withJSONObject: command) + Data([10]))
    return try read()
  }

  // Applies the properties above, as if someone changed the phone.
  func update() throws {
    var phone: [String: Any] = [
      "udids": udids, "name": "Test phone", "locked": locked, "trusted": trusted, "page": page,
      "available": available, "apps": apps.map(\.json), "deletions": deletions,
    ]
    phone["truncate"] = truncate
    try send(["phone": phone])
  }

  // Finishes a deletion that was told to wait.
  func release() throws { try send(["release": true]) }

  // App IDs still installed.
  func installed() throws -> [String] { try send([:])["apps"] as? [String] ?? [] }

  // Every deletion the phone was asked for, in order.
  func requests() throws -> [String] {
    let log = try send([:])["log"] as? [String] ?? []
    XCTAssertFalse(log.contains { $0.hasPrefix("unexpected") })
    return log.filter { $0.hasPrefix("uninstall ") }.map { String($0.dropFirst(10)) }
  }
}
