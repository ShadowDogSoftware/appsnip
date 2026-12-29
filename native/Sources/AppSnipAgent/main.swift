import Foundation

// MCP stdio adapter for AppSnip. It only passes requests to the running app, which decides
// what to share. It reads no files, uses no network and can't approve or delete anything.
struct Tool {
  let name: String
  let description: String
}

let tools = [
  Tool(
    name: "get_summary",
    description: "Count the apps on the iPhone the user scanned in AppSnip, and their total size."),
  Tool(
    name: "list_apps",
    description:
      "List apps the user could delete, with sizes, days used if known, and warnings. Returns temporary references."
  ),
  Tool(
    name: "suggest_apps",
    description:
      "Show the user a suggested list in AppSnip. This deletes nothing. Only the user can approve and delete."
  ),
]
let session = (0..<2).map { _ in UUID().uuidString }.joined()
var client = ""

func ask(_ operation: Int32, _ data: Data) -> String {
  // Turning access off and on replaces the app's port. The first try after that can find
  // nothing or a stale port, so look twice.
  for _ in 0..<2 {
    guard let port = CFMessagePortCreateRemote(nil, "com.shadowdog.appsnip.agent" as CFString)
    else { continue }
    var reply: Unmanaged<CFData>?
    let status = CFMessagePortSendRequest(
      port, operation, data as CFData, 2, 5, CFRunLoopMode.defaultMode.rawValue, &reply)
    if status == kCFMessagePortSuccess, let reply,
      let answer = String(data: reply.takeRetainedValue() as Data, encoding: .utf8)
    {
      return answer
    }
    guard status == kCFMessagePortIsInvalid || status == kCFMessagePortTransportError else { break }
    CFMessagePortInvalidate(port)
  }
  return
    #"{"error":"unavailable","message":"Ask the user to open AppSnip, scan their iPhone and turn on Agent Access. If they already have, this helper may be blocked by a sandbox: it should be set up as an MCP server, not run as a shell command."}"#
}

func call(_ name: String, arguments: [String: Any]) -> [String: Any]? {
  guard let index = tools.firstIndex(where: { $0.name == name }),
    arguments.keys.allSatisfy({ name == "suggest_apps" && $0 == "references" })
  else { return nil }
  var payload = arguments
  payload["session"] = session
  payload["client"] = client
  payload["pid"] = getpid()
  guard JSONSerialization.isValidJSONObject(payload),
    let data = try? JSONSerialization.data(withJSONObject: payload), data.count <= 65536
  else { return nil }
  // Clients usually give a tool a minute, so leave time to answer.
  let deadline = Date().addingTimeInterval(45)
  var text = ask(Int32(index + 1), data)
  while text.contains(#""error":"permission_needed""#), Date() < deadline {
    Thread.sleep(forTimeInterval: 0.5)
    text = ask(Int32(index + 1), data)
  }
  return ["content": [["type": "text", "text": text]], "isError": text.contains("\"error\":")]
}

func schema(for tool: Tool) -> [String: Any] {
  var schema: [String: Any] = [
    "type": "object", "properties": [String: Any](), "additionalProperties": false,
  ]
  if tool.name == "suggest_apps" {
    schema["properties"] = [
      "references": [
        "type": "array", "items": ["type": "string"], "uniqueItems": true, "minItems": 1,
        "description": "References from list_apps",
      ] as [String: Any]
    ]
    schema["required"] = ["references"]
  }
  return schema
}

func handle(_ request: [String: Any]) -> [String: Any]? {
  guard let id = request["id"], id is String || id is Int else { return nil }
  var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
  let params = request["params"] as? [String: Any] ?? [:]
  switch request["method"] as? String {
  case "initialize":
    let info = params["clientInfo"] as? [String: Any]
    client = info?["title"] as? String ?? info?["name"] as? String ?? ""
    response["result"] =
      [
        "protocolVersion": "2025-06-18", "capabilities": ["tools": [String: Any]()],
        "serverInfo": ["name": "appsnip", "version": "1.0.0"],
      ] as [String: Any]
  case "ping": response["result"] = [String: Any]()
  case "tools/list":
    response["result"] = [
      "tools": tools.map {
        ["name": $0.name, "description": $0.description, "inputSchema": schema(for: $0)]
          as [String: Any]
      }
    ]
  case "tools/call":
    if let name = params["name"] as? String,
      let result = call(name, arguments: params["arguments"] as? [String: Any] ?? [:])
    {
      response["result"] = result
    } else {
      response["error"] =
        ["code": -32602, "message": "Unknown tool or invalid arguments"] as [String: Any]
    }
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
