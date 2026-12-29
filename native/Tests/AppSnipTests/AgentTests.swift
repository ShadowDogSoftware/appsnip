import Foundation
import XCTest

@testable import AppSnip

final class AgentTests: XCTestCase {
  private func call(_ name: String, references: [String]? = nil) async throws -> [String: Any] {
    let directory = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let command = directory.appendingPathComponent("AppSnipAgent")
    let params: [String: Any] = [
      "name": name, "arguments": references.map { ["references": $0] } ?? [:],
    ]
    let request = try JSONSerialization.data(withJSONObject: [
      "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params,
    ])
    let bytes = try await Task.detached {
      let process = Process()
      process.executableURL = command
      let input = Pipe()
      let output = Pipe()
      process.standardInput = input
      process.standardOutput = output
      try process.run()
      try input.fileHandleForWriting.write(contentsOf: request + Data([10]))
      try input.fileHandleForWriting.close()
      let data = try output.fileHandleForReading.readToEnd()
      process.waitUntilExit()
      return data
    }.value
    let data = try XCTUnwrap(bytes)
    let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    if message["error"] != nil { return ["error": "disconnected"] }
    let result = try XCTUnwrap(message["result"] as? [String: Any])
    let content = try XCTUnwrap(result["content"] as? [[String: String]])
    let text = try XCTUnwrap(content.first?["text"])
    XCTAssertFalse(text.contains("example.appsnip"))
    XCTAssertFalse(text.contains("Summit Run"))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
  }

  @MainActor
  func testDraftExpiresWithoutExtendingOnReadAndRevocationRejectsOldReferences() async throws {
    var time = ContinuousClock.now
    let model = AppModel(now: { time })
    model.loadDemo()
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    let list = try await call("recommendations.list")
    let items = try XCTUnwrap(list["items"] as? [[String: String]])
    let ref = try XCTUnwrap(items.first?["reference"])
    for references in [[ref, ref], ["example.appsnip.summit"], [ref, "unknown"]] {
      let result = try await call("review.draft", references: references)
      XCTAssertNotNil(result["error"])
      XCTAssertTrue(model.draftIDs.isEmpty)
    }
    time = time.advanced(by: .seconds(1799))
    _ = try await call("recommendations.list")
    let accepted = try await call("review.draft", references: [ref])
    XCTAssertEqual(accepted["selected"] as? Int, 0)
    XCTAssertTrue(model.agentDraft)
    time = time.advanced(by: .seconds(1))
    let expired = try await call("review.draft", references: [ref])
    XCTAssertNotNil(expired["error"])
    XCTAssertFalse(model.agentDraft)
    XCTAssertTrue(model.draftIDs.isEmpty)
    let renewed = try await call("recommendations.list")
    let fresh = try XCTUnwrap((renewed["items"] as? [[String: String]])?.first?["reference"])
    XCTAssertNotEqual(fresh, ref)
    model.setAgentEnabled(false)
    model.setAgentEnabled(true)
    XCTAssertTrue(model.agentEnabled)
    let revoked = try await call("review.draft", references: [fresh])
    XCTAssertNotNil(revoked["error"])
    XCTAssertTrue(model.selected.isEmpty && model.receipts.isEmpty && !model.running)
    XCTAssertEqual(model.apps, Demo.inventory.apps)
  }

  @MainActor
  func testUnknownOutcomeRevokesAgentAndRecheckDoesNotRestoreIt() async throws {
    let model = AppModel(simulateStep: { _ in throw ScanError.timeout })
    model.loadDemo()
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    XCTAssertTrue(model.agentEnabled)
    model.toggle(try XCTUnwrap(model.apps.first(where: \.canSelect)))
    model.simulateRemoval(review: model.demoReview, loss: true, recovered: model.selected)
    for _ in 0..<100 where model.running { try await Task.sleep(for: .milliseconds(10)) }
    let pending = try XCTUnwrap(model.journal.pendingRecheck)
    XCTAssertFalse(model.agentEnabled)
    model.setAgentEnabled(true)
    model.previewDraft()
    XCTAssertFalse(model.agentEnabled || model.agentDraft)
    model.recheckDemo(receiptID: pending.id)
    XCTAssertEqual(model.receipts.first?.recheck, .listed)
    XCTAssertFalse(model.agentEnabled || model.agentDraft)
    XCTAssertTrue(model.selected.isEmpty)
  }

  @MainActor
  func testStdioAgentCanDraftButCannotSelectOrReuseStaleReferences() async throws {
    let model = AppModel()
    model.setAgentEnabled(true)
    XCTAssertFalse(model.agentEnabled)
    model.loadDemo()
    model.setAgentEnabled(true)
    defer { model.setAgentEnabled(false) }
    XCTAssertTrue(model.agentEnabled)
    let summary = try await call("analysis.summary")
    XCTAssertEqual(summary["reviewable"] as? Int, 3)
    let list = try await call("recommendations.list")
    let items = try XCTUnwrap(list["items"] as? [[String: String]])
    let ref = try XCTUnwrap(items.first?["reference"])
    let draft = try await call("review.draft", references: [ref])
    XCTAssertEqual(draft["selected"] as? Int, 0)
    XCTAssertEqual(model.draftIDs.count, 1)
    let revision = model.draftRevision
    _ = try await call("review.draft", references: [ref])
    XCTAssertNotEqual(revision, model.draftRevision)
    let forbidden = try await call("remove", references: [ref])
    XCTAssertNotNil(forbidden["error"])
    XCTAssertFalse(model.running)
    XCTAssertTrue(model.selected.isEmpty)
    model.refresh()
    let expired = try await call("review.draft", references: [ref])
    XCTAssertNotNil(expired["error"])
    XCTAssertTrue(model.draftIDs.isEmpty)
    model.disconnect()
    XCTAssertFalse(model.agentEnabled)
    let disabled = try await call("analysis.summary")
    XCTAssertNotNil(disabled["error"])
  }
}
