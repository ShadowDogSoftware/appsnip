import Foundation
import XCTest

// One running agent helper, as an MCP client would start it.
final class AgentProcess: @unchecked Sendable {
  struct Reply: @unchecked Sendable {
    let text: String
    let body: [String: Any]
    var error: String? { body["error"] as? String }
    var apps: [[String: Any]] { body["apps"] as? [[String: Any]] ?? [] }
    var references: [String] { apps.compactMap { $0["reference"] as? String } }
  }

  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()

  init(name: String) throws {
    let directory = Bundle(for: AgentProcess.self).bundleURL.deletingLastPathComponent()
    process.executableURL = directory.appendingPathComponent("AppSnipAgent")
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    _ = try send("initialize", ["clientInfo": ["name": name, "version": "1"]])
  }

  var pid: pid_t { process.processIdentifier }

  deinit { process.terminate() }

  private func send(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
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

  // Off the main thread, because the app answers on it.
  func call(_ tool: String, references: [String]? = nil) async throws -> Reply {
    try await Task.detached { [self] in
      let message = try send(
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
}
