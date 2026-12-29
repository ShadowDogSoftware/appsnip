import AppKit
import SwiftUI
import XCTest

@testable import AppSnip

final class AgentTests: XCTestCase {
  @MainActor
  private func scanned(
    host: @escaping (pid_t) -> AgentHost? = { _ in nil },
    remove: @escaping @Sendable (Data) -> RemovalResult = { _ in .sent(nil) }
  ) async throws -> AppModel {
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
      }, removeApp: remove, findAgentHost: host)
    model.scanUSB()
    for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    return model
  }

  // Makes a request that needs permission, then answers it as the owner would.
  @MainActor
  private func ask(_ agent: AgentProcess, _ tool: String, in model: AppModel, allow: Bool)
    async throws -> (AgentBridge.Client, AgentProcess.Reply)
  {
    async let reply = agent.call(tool)
    for _ in 0..<500 where model.agentRequest == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    let client = try XCTUnwrap(model.agentRequest)
    model.answerAgent(client, allow: allow)
    return (client, try await reply)
  }

  @MainActor
  func testEachAgentNeedsPermissionToSeeARealPhone() async throws {
    let model = try await scanned()
    let agent = try AgentProcess(name: "Helper\n<b>One</b>")
    let off = try await agent.call("list_apps")
    XCTAssertEqual(off.error, "unavailable")
    XCTAssertNil(model.agentRequest)
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    // One click: the request waits for the answer instead of failing.
    let (client, list) = try await ask(agent, "list_apps", in: model, allow: true)
    XCTAssertEqual(client.name, "HelperbOneb", "The name can’t carry markup or line breaks.")
    XCTAssertEqual(
      Set(list.apps.compactMap { $0["name"] as? String }), ["Tiny Racer", "Sample Bank"])
    XCTAssertNotNil(list.apps.first { $0["name"] as? String == "Sample Bank" }?["warnings"])
    for secret in ["Private name", "iPhone17", "example.", "Office Tools", "System Thing"] {
      XCTAssertFalse(list.text.contains(secret), secret)
    }
    XCTAssertNil(list.apps.first?["daysUsedOfLast30"], "Unknown use is left out, not zero.")

    let other = try AgentProcess(name: "Other")
    let (_, refused) = try await ask(other, "list_apps", in: model, allow: false)
    XCTAssertEqual(refused.error, "denied")
    XCTAssertFalse(refused.text.contains("Tiny Racer"))
    let again = try await other.call("suggest_apps", references: list.references)
    XCTAssertEqual(again.error, "denied")
    XCTAssertNil(model.agentRequest, "A refused agent can’t keep asking.")
    XCTAssertFalse(model.agentDraft)

    model.setAgentEnabled(false)
    model.setAgentEnabled(true)
    XCTAssertTrue(model.allowedAgents.isEmpty)
    let (_, restarted) = try await ask(agent, "get_summary", in: model, allow: true)
    XCTAssertNil(restarted.error, "Turning access off ends every permission.")
    model.disconnect()
    XCTAssertFalse(model.agentEnabled)
  }

  @MainActor
  func testOneAnswerCoversEveryHelperFromTheSameApp() async throws {
    // Some agents run the helper again for each request.
    var app = AgentHost(id: "100-1", name: "Some Agent")
    let model = try await scanned(host: { _ in app })
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    let (client, list) = try await ask(
      try AgentProcess(name: "one"), "list_apps", in: model, allow: true)
    XCTAssertEqual(client.name, "Some Agent")
    let reply = try await AgentProcess(name: "two").call(
      "suggest_apps", references: list.references)
    XCTAssertNil(reply.error)
    XCTAssertNil(model.agentRequest)
    XCTAssertEqual(model.allowedAgents.count, 1)
    app = AgentHost(id: "200-1", name: "Another App")
    let (second, _) = try await ask(
      try AgentProcess(name: "one"), "list_apps", in: model, allow: false)
    XCTAssertEqual(second.name, "Another App", "Another app has to ask.")
  }

  func testFindsTheAppBehindAHelper() throws {
    XCTAssertNil(AgentHost.find(getpid()), "Only a helper can ask.")
    XCTAssertNil(AgentHost.find(1))
    let (one, two) = (try AgentProcess(name: "one"), try AgentProcess(name: "two"))
    // Both come from whichever app is running these tests, if any.
    XCTAssertEqual(AgentHost.find(one.pid), AgentHost.find(two.pid))
  }

  @MainActor
  func testSuggestionsOnlyShowAListToTheOwner() async throws {
    let model = try await scanned(remove: { _ in
      XCTFail("An agent can’t delete")
      return .sent(nil)
    })
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    let agent = try AgentProcess(name: "Helper")
    _ = try await ask(agent, "get_summary", in: model, allow: true)
    let refs = try await agent.call("list_apps").references
    for bad in [[refs[0], refs[0]], ["example.tiny-racer"], [refs[0], "unknown"], []] {
      let reply = try await agent.call("suggest_apps", references: bad)
      XCTAssertNotNil(reply.error)
      XCTAssertFalse(model.agentDraft)
    }
    for tool in ["delete_apps", "remove", "approve"] {
      let reply = try await agent.call(tool, references: refs)
      XCTAssertEqual(reply.error, "protocol")
    }
    let reply = try await agent.call("suggest_apps", references: refs)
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
    let kept = try await agent.call("suggest_apps", references: refs)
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
    let agent = try AgentProcess(name: "Helper")
    let first = try await agent.call("list_apps").references
    XCTAssertEqual(first.count, 3)
    time = time.advanced(by: .seconds(1799))
    let same = try await agent.call("list_apps").references
    XCTAssertEqual(first, same)
    let draft = try await agent.call("suggest_apps", references: [first[0]])
    XCTAssertNil(draft.error)
    XCTAssertTrue(model.agentDraft && model.selected.isEmpty)
    time = time.advanced(by: .seconds(1))
    let late = try await agent.call("suggest_apps", references: [first[0]])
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
