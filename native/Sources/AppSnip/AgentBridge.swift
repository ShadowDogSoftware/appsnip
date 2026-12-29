import Foundation

// Lets a local MCP helper read a short app list and suggest apps. It has no way to approve
// or delete. Demo data is made up, so only a real iPhone's list needs the owner's permission.
@MainActor
final class AgentBridge {
  // Permission covers everything started from one app. An agent without one is identified by
  // a random number that only its own helper knows.
  struct Client: Equatable, Identifiable {
    let id: String
    let name: String
  }

  private struct Request: Decodable {
    let session: String
    let client: String?
    let pid: Int32?
    let references: [String]?
  }

  private weak var model: AppModel?
  private var port: CFMessagePort?
  private var references = [String: String]()

  init(model: AppModel) throws {
    self.model = model
    var context = CFMessagePortContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
      retain: nil, release: nil, copyDescription: nil)
    let callback: CFMessagePortCallBack = { _, operation, payload, pointer in
      guard let pointer, let payload, CFDataGetLength(payload) <= 65536 else { return nil }
      let bridge = Unmanaged<AgentBridge>.fromOpaque(pointer).takeUnretainedValue()
      let response = MainActor.assumeIsolated { bridge.request(operation, data: payload as Data) }
      return Unmanaged.passRetained(response as CFData)
    }
    guard
      let port = CFMessagePortCreateLocal(
        nil, "com.shadowdog.appsnip.agent" as CFString, callback, &context, nil)
    else { throw ScanError.unavailable }
    self.port = port
    CFMessagePortSetDispatchQueue(port, .main)
  }

  func stop() {
    if let port { CFMessagePortInvalidate(port) }
    port = nil
    references.removeAll()
  }

  func invalidateReferences() { references.removeAll() }

  deinit {
    if let port { CFMessagePortInvalidate(port) }
  }

  private func refuse(_ code: String, _ message: String) -> [String: Any] {
    ["error": code, "message": message]
  }

  func request(_ operation: Int32, data: Data) -> Data {
    (try? JSONSerialization.data(withJSONObject: answer(operation, data: data))) ?? Data("{}".utf8)
  }

  private func answer(_ operation: Int32, data: Data) -> [String: Any] {
    guard let request = try? JSONDecoder().decode(Request.self, from: data),
      (32...128).contains(request.session.utf8.count)
    else { return refuse("invalid", "The request wasn’t valid.") }
    guard let model, model.agentEnabled, model.canUseAgent else {
      return refuse(
        "unavailable", "Ask the user to scan their iPhone and turn on Agent Access in AppSnip.")
    }
    if model.source == .usb {
      let host = request.pid.flatMap(model.findAgentHost)
      let allowed = (host?.name ?? request.client ?? "").filter {
        $0.isLetter || $0.isNumber || " -.".contains($0)
      }
      let name = String(allowed.prefix(40)).trimmingCharacters(in: .whitespaces)
      let client = Client(id: host?.id ?? request.session, name: name.isEmpty ? "An agent" : name)
      switch model.agentPermission(for: client) {
      case .allowed: break
      case .denied:
        return refuse(
          "denied",
          "The user didn’t allow access. Don’t ask again unless they turn Agent Access off and on in AppSnip."
        )
      case .waiting:
        return refuse(
          "permission_needed",
          "AppSnip is asking the user for permission. Ask them to choose Allow there, then try again."
        )
      }
    }
    model.expireDraftIfNeeded()
    let candidates = model.agentCandidates
    switch operation {
    case 1 where request.references == nil:
      return [
        "source": model.source == .demo ? "demo" : "iphone", "apps": model.apps.count,
        "canBeDeleted": candidates.count, "measuredBytes": model.apps.sum(\.totalBytes) ?? 0,
        "usageAvailable": model.activity != nil,
      ]
    case 2 where request.references == nil:
      model.startDraftWindow()
      return [
        "source": model.source == .demo ? "demo" : "iphone",
        "usageAvailable": model.activity != nil,
        "note":
          "Missing usage doesn’t mean an app is unused. Only the user can approve and delete apps, in AppSnip.",
        "apps": candidates.map { app -> [String: Any] in
          let reference = references[app.id] ?? UUID().uuidString
          references[app.id] = reference
          var row: [String: Any] = [
            "reference": reference, "name": app.displayLabel,
            "appBytes": app.appBytes ?? 0, "dataBytes": app.dataBytes ?? 0,
          ]
          if let days = app.activeDays { row["daysUsedOfLast30"] = days }
          let warnings = DeletionRules.warnings(for: app)
          if !warnings.isEmpty { row["warnings"] = warnings }
          return row
        },
      ]
    case 3:
      guard let requested = request.references, !requested.isEmpty,
        requested.count == Set(requested).count
      else { return refuse("invalid", "Send at least one reference, without duplicates.") }
      let items = candidates.filter { app in
        references[app.id].map(requested.contains) == true
      }
      guard items.count == requested.count else {
        return refuse("expired", "Some references are unknown or expired. Call list_apps again.")
      }
      guard model.suggest(items) else {
        return refuse("busy", "The user is reviewing a deletion. Try again later.")
      }
      return [
        "suggested": items.count, "bytes": items.sum(\.totalBytes) ?? 0,
        "next": "The user can now see these suggestions in AppSnip and decide what to add.",
      ]
    default: return refuse("invalid", "The request wasn’t valid.")
    }
  }
}
