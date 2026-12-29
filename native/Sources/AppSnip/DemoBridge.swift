import Foundation

// This port intentionally has no access to connected phones.
// It is not an authenticated transport for private data.
@MainActor
final class DemoBridge {
  private weak var model: AppModel?
  private var port: CFMessagePort?
  private var references = [String: String]()

  init(model: AppModel) throws {
    self.model = model
    var context = CFMessagePortContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
      retain: nil, release: nil, copyDescription: nil)
    let callback: CFMessagePortCallBack = { _, operation, payload, pointer in
      guard let pointer, let payload, CFDataGetLength(payload) <= 4096 else { return nil }
      let bridge = Unmanaged<DemoBridge>.fromOpaque(pointer).takeUnretainedValue()
      let response = MainActor.assumeIsolated { bridge.request(operation, data: payload as Data) }
      return Unmanaged.passRetained(response as CFData)
    }
    guard
      let port = CFMessagePortCreateLocal(
        nil, "com.shadowdog.appsnip.demo" as CFString,
        callback, &context, nil)
    else {
      throw ScanError.unavailable
    }
    self.port = port
    CFMessagePortSetDispatchQueue(port, .main)
  }

  func stop() {
    if let port { CFMessagePortInvalidate(port) }
    port = nil
    references.removeAll()
  }

  func invalidateReferences() {
    references.removeAll()
  }

  deinit {
    if let port { CFMessagePortInvalidate(port) }
  }

  func request(_ operation: Int32, data: Data) -> Data {
    let refused = Data(#"{"error":"unavailable"}"#.utf8)
    guard let model, model.agentEnabled, model.source == .demo, !model.running, !model.busy,
      model.apps.allSatisfy(\.isDemo),
      let params = try? JSONDecoder().decode([String: [String]].self, from: data)
    else { return refused }
    model.expireDraftIfNeeded()
    let candidates = model.apps.filter(\.canSelect)
    let output: [String: Any]
    switch operation {
    case 1 where params.isEmpty:
      output = [
        "demo": true, "apps": model.apps.count, "protected": model.apps.filter(\.isProtected).count,
        "reviewable": candidates.count, "requiresOwnerReview": true,
      ]
    case 2 where params.isEmpty:
      model.startDraftWindow()
      let rows = candidates.map { app -> [String: String] in
        let reference = references[app.id] ?? UUID().uuidString
        references[app.id] = reference
        let size = (app.totalBytes ?? 0) >= 1_000_000_000 ? "1 GB or more" : "under 1 GB"
        return ["reference": reference, "size": size, "reason": "owner_intent"]
      }
      output = ["demo": true, "items": rows]
    case 3:
      guard params.count == 1, let requested = params["references"], !requested.isEmpty,
        requested.count == Set(requested).count, model.selected.isEmpty
      else { return refused }
      let items = candidates.filter { app in
        guard let reference = references[app.id] else { return false }
        return requested.contains(reference)
      }
      guard items.count == requested.count else { return refused }
      model.previewDraft(items)
      output = [
        "demo": true, "suggestions": items.count, "selected": 0, "requiresOwnerReview": true,
      ]
    default: return refused
    }
    do { return try JSONSerialization.data(withJSONObject: output) } catch { return refused }
  }
}
