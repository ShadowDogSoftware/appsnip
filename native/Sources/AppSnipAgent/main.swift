import Foundation

// Local, synthetic-only MCP stdio adapter. No files, networking, device APIs or write tools.
let tools = [
  ("analysis.summary", "Count synthetic apps and protections"),
  ("recommendations.list", "Get temporary references to reviewable demo apps"),
  ("review.draft", "Present an unselected demo draft to the Mac user"),
]

func call(_ method: String, arguments: [String: Any]) -> [String: Any]? {
  guard let index = tools.firstIndex(where: { $0.0 == method }),
    let data = try? JSONSerialization.data(withJSONObject: arguments), data.count <= 4096,
    let port = CFMessagePortCreateRemote(nil, "com.shadowdog.appsnip.demo" as CFString)
  else { return nil }
  var reply: Unmanaged<CFData>?
  let status = CFMessagePortSendRequest(
    port, Int32(index + 1), data as CFData, 2, 2,
    CFRunLoopMode.defaultMode.rawValue, &reply)
  guard status == kCFMessagePortSuccess, let reply else { return nil }
  let payload = reply.takeRetainedValue() as Data
  guard payload.count <= 8192, let text = String(data: payload, encoding: .utf8) else { return nil }
  return ["content": [["type": "text", "text": text]], "isError": text.contains("\"error\"")]
}

func handle(_ request: [String: Any]) -> [String: Any]? {
  guard let id = request["id"], id is String || id is Int else { return nil }
  var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
  switch request["method"] as? String {
  case "initialize":
    response["result"] =
      [
        "protocolVersion": "2025-06-18", "capabilities": ["tools": [String: Any]()],
        "serverInfo": ["name": "appsnip-demo", "version": "0.1.0"],
      ] as [String: Any]
  case "ping": response["result"] = [String: Any]()
  case "tools/list":
    response["result"] = [
      "tools": tools.map { name, description -> [String: Any] in
        var schema: [String: Any] = [
          "type": "object", "properties": [String: Any](), "additionalProperties": false,
        ]
        if name == "review.draft" {
          schema["properties"] = [
            "references": [
              "type": "array", "items": ["type": "string"],
              "uniqueItems": true, "minItems": 1,
            ] as [String: Any]
          ]
          schema["required"] = ["references"]
        }
        return ["name": name, "description": description, "inputSchema": schema]
      }
    ]
  case "tools/call":
    guard let params = request["params"] as? [String: Any], let name = params["name"] as? String,
      let arguments = (params["arguments"] ?? [String: Any]()) as? [String: Any],
      let result = call(name, arguments: arguments)
    else {
      response["error"] =
        ["code": -32602, "message": "Invalid tool or AppSnip demo access unavailable"]
        as [String: Any]
      break
    }
    response["result"] = result
  default:
    response["error"] = ["code": -32601, "message": "Method not found"] as [String: Any]
  }
  return response
}

while let line = readLine() {
  guard line.utf8.count <= 65536,
    let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
    let response = handle(request)
  else { continue }
  do {
    var encoded = try JSONSerialization.data(withJSONObject: response)
    encoded.append(10)
    try FileHandle.standardOutput.write(contentsOf: encoded)
  } catch { exit(1) }
}
