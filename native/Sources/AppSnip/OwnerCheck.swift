import AppKit
import LocalAuthentication

enum OwnerCheck {
  case verified, cancelled, denied, unavailable

  @MainActor
  static func evaluate(count: Int) async -> Self {
    let noun = count == 1 ? "app" : "apps"
    return await evaluate(
      reason: "Confirm the simulation for \(count) fictional \(noun). No iPhone will change.")
  }

  @MainActor
  static func evaluate(reason: String) async -> Self {
    guard NSApp?.isActive == true, !Task.isCancelled else { return .cancelled }
    let context = LAContext()
    defer { context.invalidate() }
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
      return .unavailable
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, error in
          let result: Self
          if ok {
            result = .verified
          } else {
            switch (error as? LAError)?.code {
            case .userCancel, .appCancel, .systemCancel: result = .cancelled
            case .authenticationFailed: result = .denied
            default: result = .unavailable
            }
          }
          continuation.resume(returning: result)
        }
      }
    } onCancel: {
      context.invalidate()
    }
  }
}
