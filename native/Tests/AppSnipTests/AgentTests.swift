import AppKit
import SwiftUI
import XCTest

@testable import AppSnip

final class AgentTests: XCTestCase {
  // One running helper, as an MCP client would start it.
  private final class Agent: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(name: String) throws {
      let directory = Bundle(for: AgentTests.self).bundleURL.deletingLastPathComponent()
      process.executableURL = directory.appendingPathComponent("AppSnipAgent")
      process.standardInput = input
      process.standardOutput = output
      try process.run()
      _ = try send("initialize", ["clientInfo": ["name": name, "version": "1"]])
    }

    deinit { process.terminate() }

    func send(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
      let request = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
      ])
      try input.fileHandleForWriting.write(contentsOf: request + Data([10]))
      var line = Data()
      while line.last != 10 {
        let bytes = output.fileHandleForReading.availableData
        if bytes.isEmpty { throw CocoaError(.fileReadUnknown) }
        line += bytes
      }
      return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
    }
  }

  private struct Reply: @unchecked Sendable {
    let text: String
    let body: [String: Any]
    var error: String? { body["error"] as? String }
    var apps: [[String: Any]] { body["apps"] as? [[String: Any]] ?? [] }
    var references: [String] { apps.compactMap { $0["reference"] as? String } }
  }

  // Off the main thread, because the app answers on it.
  private func call(_ agent: Agent, _ tool: String, references: [String]? = nil) async throws
    -> Reply
  {
    try await Task.detached {
      let message = try agent.send(
        "tools/call",
        ["name": tool, "arguments": references.map { ["references": $0] } ?? [String: Any]()])
      guard let result = message["result"] as? [String: Any] else {
        return Reply(text: "", body: ["error": "protocol"])
      }
      let text = try XCTUnwrap((result["content"] as? [[String: String]])?.first?["text"])
      let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
      XCTAssertEqual(result["isError"] as? Bool, body?["error"] != nil)
      return Reply(text: text, body: body ?? [:])
    }.value
  }

  @MainActor
  private func scanned(_ remove: @escaping @Sendable (Data) -> RemovalResult = { _ in .sent(nil) })
    async throws -> AppModel
  {
    let rows: [[String: Any]] = [
      ("Tiny Racer", nil, "User"), ("Sample Bank", "Sensitive category signal", "User"),
      ("Office Tools", "Work or managed", "User"), ("System Thing", nil, "System"),
    ].map { name, reason, kind in
      [
        "bundleId": "example.\(name.lowercased().replacingOccurrences(of: " ", with: "-"))",
        "name": name, "version": "1", "build": "1", "applicationType": kind,
        "reason": reason ?? NSNull(), "protected": true, "keepById": true,
        "unverifiedStorage": ["staticDiskUsage": 200_000_000, "dynamicDiskUsage": 5_000_000],
      ]
    }
    let data = try JSONSerialization.data(withJSONObject: [
      "appCount": rows.count, "unmatchedKeeps": 0, "apps": rows,
      "usbTag": Data(repeating: 3, count: 32).base64EncodedString(),
      "inventoryTag": Data(repeating: 5, count: 32).base64EncodedString(),
      "phone": ["product": "iPhone17,1", "name": "Private name", "osVersion": "27.3"],
    ])
    let model = AppModel(
      readUSB: { _ in try InventoryReader.decode(data) },
      authorizeRemoval: { _ in
        XCTFail("An agent can’t start authentication")
        return .denied
      }, removeApp: remove)
    model.scanUSB()
    for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    return model
  }

  @MainActor
  func testEachAgentNeedsPermissionToSeeARealPhone() async throws {
    let model = try await scanned()
    let agent = try Agent(name: "Helper\n<b>One</b>")
    let off = try await call(agent, "list_apps")
    XCTAssertEqual(off.error, "unavailable")
    XCTAssertNil(model.agentRequest)
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    for tool in ["get_summary", "list_apps"] {
      let waiting = try await call(agent, tool)
      XCTAssertEqual(waiting.error, "permission_needed")
      XCTAssertFalse(waiting.text.contains("Tiny Racer"))
    }
    let client = try XCTUnwrap(model.agentRequest)
    XCTAssertEqual(client.name, "HelperbOneb", "The name can’t carry markup or line breaks.")
    model.answerAgent(client, allow: true)
    let list = try await call(agent, "list_apps")
    XCTAssertEqual(
      Set(list.apps.compactMap { $0["name"] as? String }), ["Tiny Racer", "Sample Bank"])
    XCTAssertNotNil(list.apps.first { $0["name"] as? String == "Sample Bank" }?["warnings"])
    for secret in ["Private name", "iPhone17", "example.", "Office Tools", "System Thing"] {
      XCTAssertFalse(list.text.contains(secret), secret)
    }
    XCTAssertNil(list.apps.first?["daysUsedOfLast30"], "Unknown use is left out, not zero.")

    let other = try Agent(name: "Other")
    let second = try await call(other, "list_apps")
    XCTAssertEqual(second.error, "permission_needed")
    model.answerAgent(try XCTUnwrap(model.agentRequest), allow: false)
    let denied = try await call(other, "suggest_apps", references: list.references)
    XCTAssertEqual(denied.error, "denied")
    XCTAssertNil(model.agentRequest, "A refused agent can’t keep asking.")
    XCTAssertFalse(model.agentDraft)

    model.setAgentEnabled(false)
    model.setAgentEnabled(true)
    let again = try await call(agent, "list_apps")
    XCTAssertEqual(again.error, "permission_needed", "Turning access off ends every permission.")
    model.disconnect()
    XCTAssertFalse(model.agentEnabled)
  }

  @MainActor
  func testSuggestionsOnlyShowAListToTheOwner() async throws {
    let model = try await scanned { _ in
      XCTFail("An agent can’t delete")
      return .sent(nil)
    }
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    let agent = try Agent(name: "Helper")
    _ = try await call(agent, "get_summary")
    model.answerAgent(try XCTUnwrap(model.agentRequest), allow: true)
    let refs = try await call(agent, "list_apps").references
    for bad in [[refs[0], refs[0]], ["example.tiny-racer"], [refs[0], "unknown"], []] {
      let reply = try await call(agent, "suggest_apps", references: bad)
      XCTAssertNotNil(reply.error)
      XCTAssertFalse(model.agentDraft)
    }
    for tool in ["delete_apps", "remove", "approve"] {
      let reply = try await call(agent, tool, references: refs)
      XCTAssertEqual(reply.error, "protocol")
    }
    let reply = try await call(agent, "suggest_apps", references: refs)
    XCTAssertEqual(reply.body["suggested"] as? Int, 2)
    XCTAssertTrue(model.agentDraft)
    XCTAssertEqual(model.page, .apps)
    XCTAssertTrue(
      model.storageReviewIDs.isEmpty && model.removalPlan == nil && !model.checkingOwner)
    XCTAssertEqual(model.apps.count, 3)
    model.reviewDraft()
    XCTAssertEqual(model.storageReviewIDs, ["example.tiny-racer", "example.sample-bank"])
    XCTAssertFalse(model.agentDraft)
    XCTAssertNil(model.removalPlan, "Adding to the review isn’t approval.")
    model.setKeep(.connection, for: try XCTUnwrap(model.apps.first { $0.name == "Tiny Racer" }))
    let kept = try await call(agent, "suggest_apps", references: refs)
    XCTAssertEqual(kept.error, "expired", "A kept app can’t be suggested.")
  }

  @MainActor
  func testDemoReferencesExpireAndUnknownResultsEndAccess() async throws {
    var time = ContinuousClock.now
    let model = AppModel(now: { time }, simulateStep: { _ in throw ScanError.timeout })
    model.setAgentEnabled(true)
    XCTAssertFalse(model.agentEnabled, "There’s nothing to share before a scan or demo.")
    model.loadDemo()
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    let agent = try Agent(name: "Helper")
    let first = try await call(agent, "list_apps").references
    XCTAssertEqual(first.count, 3)
    time = time.advanced(by: .seconds(1799))
    let same = try await call(agent, "list_apps").references
    XCTAssertEqual(first, same)
    let draft = try await call(agent, "suggest_apps", references: [first[0]])
    XCTAssertNil(draft.error)
    XCTAssertTrue(model.agentDraft && model.selected.isEmpty)
    time = time.advanced(by: .seconds(1))
    let late = try await call(agent, "suggest_apps", references: [first[0]])
    XCTAssertEqual(late.error, "expired")
    XCTAssertFalse(model.agentDraft)
    model.toggle(try XCTUnwrap(model.apps.first(where: \.canSelect)))
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    for _ in 0..<100 where model.running { try await Task.sleep(for: .milliseconds(10)) }
    let pending = try XCTUnwrap(model.journal.pendingRecheck)
    model.setAgentEnabled(true)
    XCTAssertFalse(model.agentEnabled)
    model.recheckDemo(receiptID: pending.id)
    XCTAssertFalse(model.agentEnabled || model.agentDraft)
  }

  @MainActor
  func testAgentScreensFit() async throws {
    _ = NSApplication.shared
    let model = try await scanned()
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    let window = NSSize(width: 910, height: 600)
    model.page = .agents
    try await renderView(RootView(model: model), size: window, name: "agent-access")
    XCTAssertTrue(model.suggest(model.agentCandidates))
    try await renderView(
      RootView(model: model), size: window, name: "agent-suggestion", appearance: .darkAqua)
  }
}
